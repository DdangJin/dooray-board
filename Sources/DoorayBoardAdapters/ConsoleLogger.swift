import Darwin
import DoorayBoardCore
import Foundation
import os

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
    private let retryClock: @Sendable () -> DispatchTime
    private let write: @Sendable (FileHandle, Data) throws -> Void
    private static let retrySeconds = 30
    private var retryAfter: DispatchTime?
    private var pendingLaunch: (LogEvent, Date)?

    public convenience init(filePath: String? = nil, maxBytes: UInt64 = 5 * 1024 * 1024, keepBytes: Int = 256 * 1024) {
        self.init(filePath: filePath, maxBytes: maxBytes, keepBytes: keepBytes, retryClock: { .now() })
    }

    init(filePath: String?, maxBytes: UInt64 = 5 * 1024 * 1024, keepBytes: Int = 256 * 1024,
         retryClock: @escaping @Sendable () -> DispatchTime,
         write: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) {
        self.filePath = filePath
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
        let timestamp = Date()
        queue.async {
            self.publish(event)
            if let deadline = self.retryAfter, let path = self.filePath, self.retryClock() >= deadline {
                self.openFile(path)
            }
            let isLaunch = event.category == "app" && event.name == "started"
            if isLaunch { self.pendingLaunch = (event, timestamp) }
            guard let file = self.file else { return }
            do {
                // Keep the launch boundary across failed writes, not an unbounded event backlog.
                if let (launch, date) = self.pendingLaunch {
                    try self.append(launch, at: date, to: file)
                    self.pendingLaunch = nil
                }
                if !isLaunch { try self.append(event, at: timestamp, to: file) }
                if self.retryAfter != nil {
                    // Opening can succeed while the disk is still full. Confirm an actual write first.
                    let recovered = LogEvent("logging", "recovered")
                    try self.append(recovered, at: Date(), to: file)
                    self.retryAfter = nil
                    self.publish(recovered)
                }
                try self.rotateIfNeeded(file)
            } catch {
                self.fileFailed("writeFailed", error: error)
            }
        }
    }

    public func flush() { queue.sync {} }

    private func publish(_ event: LogEvent) {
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
        logger.log(level: type, "\(event.publicMessage, privacy: .public)")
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

    private func append(_ event: LogEvent, at timestamp: Date, to file: FileHandle) throws {
        let data = Data("[\(formatter.string(from: timestamp))] \(event.message)\n".utf8)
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
        publish(event)
        try append(event, at: Date(), to: file)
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

        /// Counts the records of one event by the value of one field.
        public func fieldCounts(category: String, event: String, field: String) -> [String: Int] {
            let prefix = field + "="
            var counts: [String: Int] = [:]
            for record in records where record.category == category && record.event == event {
                guard let token = record.line.split(separator: " ").first(where: { $0.hasPrefix(prefix) }) else { continue }
                counts[String(token.dropFirst(prefix.count)), default: 0] += 1
            }
            return counts
        }
    }

    public static func latestEvents(at path: String, runningPIDs: [Int32]? = nil, launchedAt: Date? = nil) -> [String: String] {
        currentRun(at: path, runningPIDs: runningPIDs, launchedAt: launchedAt).latestEvents
    }

    /// Only returns structured records. A running-process lookup requires its launch time as well as its PID.
    public static func currentRun(at path: String, runningPIDs: [Int32]? = nil, launchedAt: Date? = nil) -> RunRecords {
        let none = RunRecords(records: [])
        if let runningPIDs, runningPIDs.isEmpty || launchedAt == nil { return none }
        guard let file = handle(path, writing: false), let end = try? file.seekToEnd() else { return none }
        // Frequent diagnostics can push a status record far from the end.
        let limit: UInt64 = 512 * 1024
        if end > limit { try? file.seek(toOffset: end - limit) }
        else { try? file.seek(toOffset: 0) }
        guard let data = try? file.read(upToCount: Int(limit)),
              let newline = data.lastIndex(of: 0x0a) else { return none }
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
        let record = #/^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]{12}(?:Z|[+-][0-9]{2}:[0-9]{2})\] \[([a-z-]+)\] level=(?:debug|info|warning|error) event=([a-zA-Z0-9_-]+)(?: [A-Za-z0-9_-]+=[a-zA-Z0-9_.-]+)*$/#
        var records: [(category: Substring, event: Substring, line: Substring)] = []
        for line in String(decoding: data[..<newline], as: UTF8.self).split(separator: "\n").reversed() {
            guard let match = line.wholeMatch(of: record) else { continue }
            if match.1 == "app", match.2 == "started" {
                if let runningPIDs {
                    let fields = line.split(separator: " ")
                    guard runningPIDs.contains(where: { fields.contains("pid=\($0)") }),
                          isAtOrAfterLaunch?(line) == true else { return none }
                }
                return RunRecords(records: records)
            }
            records.append((match.1, match.2, line))
        }
        // Rotation can remove the launch marker. Only keep records newer than the running app.
        guard runningPIDs != nil else { return RunRecords(records: records) }
        return RunRecords(records: records.filter { isAtOrAfterLaunch?($0.line) == true })
    }
}
