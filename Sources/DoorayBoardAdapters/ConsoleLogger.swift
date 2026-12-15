import Darwin
import DoorayBoardCore
import Foundation
import os

public final class ConsoleLogger: @unchecked Sendable, LoggerPort {
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.logger", qos: .utility)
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

    public init(filePath: String? = nil, maxBytes: UInt64 = 5 * 1024 * 1024, keepBytes: Int = 256 * 1024) {
        self.maxBytes = maxBytes
        self.keepBytes = max(0, keepBytes)
        if let filePath {
            queue.async { self.openFile(filePath) }
        }
    }

    public func log(_ event: LogEvent) {
        let timestamp = Date()
        queue.async {
            self.publish(event)
            guard let file = self.file else { return }
            do {
                try self.append(event, at: timestamp, to: file)
                try self.rotateIfNeeded(file)
            } catch {
                self.file = nil
                self.publish(LogEvent("logging", "writeFailed", level: .error, fields: ["code": .number((error as NSError).code)]))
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

    private func openFile(_ path: String) {
        guard let handle = Self.handle(path, writing: true) else {
            publish(LogEvent("logging", "openFailed", level: .error))
            return
        }
        do {
            size = try handle.seekToEnd()
            try rotateIfNeeded(handle)
            file = handle
        } catch {
            publish(LogEvent("logging", "setupFailed", level: .error, fields: ["code": .number((error as NSError).code)]))
        }
    }

    private func append(_ event: LogEvent, at timestamp: Date, to file: FileHandle) throws {
        let data = Data("[\(formatter.string(from: timestamp))] \(event.message)\n".utf8)
        try file.write(contentsOf: data)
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

    /// Only return records in this app's structured format, not legacy free text or stderr.
    public static func latestEvents(at path: String) -> [String: String] {
        guard let file = handle(path, writing: false), let end = try? file.seekToEnd() else { return [:] }
        let limit: UInt64 = 64 * 1024
        if end > limit { try? file.seek(toOffset: end - limit) }
        else { try? file.seek(toOffset: 0) }
        guard let data = try? file.read(upToCount: Int(limit)) else { return [:] }
        let record = #/^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]{12}(?:Z|[+-][0-9]{2}:[0-9]{2})\] \[([a-z-]+)\] level=(?:debug|info|warning|error) event=([a-zA-Z0-9_-]+)(?: [A-Za-z0-9_-]+=[a-zA-Z0-9_.-]+)*$/#
        var result: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let match = line.wholeMatch(of: record) else { continue }
            let category = String(match.1)
            if category == "app", match.2 == "started" { break }
            guard result[category] == nil else { continue }
            switch category {
            case "watcher" where match.2 == "status", "thread-watcher", "thread-socket", "thread-socket-rx", "dooray-log":
                result[category] = String(line)
            default: break
            }
            if result.count == 5 { break }
        }
        return result
    }
}
