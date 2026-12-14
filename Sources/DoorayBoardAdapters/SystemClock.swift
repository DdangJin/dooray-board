import DoorayBoardCore
import Foundation
import os

public struct SystemClock: ClockPort {
    public init() {}

    public func now() -> Date {
        Date()
    }
}

public struct SystemCalendar: CalendarPort {
    public var calendar: Calendar { Calendar.autoupdatingCurrent }

    public init() {}
}

private final class DispatchSchedulerToken: @unchecked Sendable, SchedulerToken {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?
    private var timer: DispatchSourceTimer?

    init(workItem: DispatchWorkItem) {
        self.workItem = workItem
    }

    init(timer: DispatchSourceTimer) {
        self.timer = timer
    }

    func cancel() {
        lock.lock()
        let item = workItem
        let src = timer
        workItem = nil
        timer = nil
        lock.unlock()
        item?.cancel()
        src?.cancel()
    }
}

public final class DispatchScheduler: @unchecked Sendable, SchedulerPort {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    @discardableResult
    public func scheduleOnce(
        after delay: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let item = DispatchWorkItem(block: action)
        let clampedDelay = max(0, delay)
        if clampedDelay >= 30.0 {
            queue.asyncAfter(wallDeadline: .now() + clampedDelay, execute: item)
        } else {
            queue.asyncAfter(deadline: .now() + clampedDelay, execute: item)
        }
        return DispatchSchedulerToken(workItem: item)
    }

    @discardableResult
    public func scheduleRepeating(
        interval: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let clamped = max(0.01, interval)
        let leewayMs = min(2000, max(50, Int((clamped * 0.2 * 1000.0).rounded())))
        timer.schedule(
            deadline: .now() + clamped,
            repeating: clamped,
            leeway: .milliseconds(leewayMs)
        )
        timer.setEventHandler(handler: action)
        timer.resume()
        return DispatchSchedulerToken(timer: timer)
    }
}

public final class ConsoleLogger: @unchecked Sendable, LoggerPort {
    private static let sessionRedactRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?i)SESSION=[^\\s;\"']+"
    )

    private let logQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.logger", qos: .utility)
    private let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()
    private var osLoggers: [String: os.Logger] = [:]

    public init() {}

    public static func extractCategory(from message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              let closeIdx = trimmed.firstIndex(of: "]"),
              closeIdx > trimmed.index(after: trimmed.startIndex) else {
            return "general"
        }
        let raw = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return raw.isEmpty ? "general" : raw
    }

    public static func redactSensitiveTokens(_ message: String) -> String {
        guard message.range(of: "SESSION=", options: [.caseInsensitive]) != nil,
              let regex = sessionRedactRegex else {
            return message
        }
        let range = NSRange(message.startIndex..., in: message)
        return regex.stringByReplacingMatches(
            in: message,
            options: [],
            range: range,
            withTemplate: "SESSION=[REDACTED]"
        )
    }

    public func log(_ message: String) {
        let timestamp = Date()
        logQueue.async { [weak self] in
            guard let self else { return }
            let safeMessage = Self.redactSensitiveTokens(message)
            let category = Self.extractCategory(from: safeMessage)
            let ts = self.formatter.string(from: timestamp)
            let osLogger: os.Logger
            if let existing = self.osLoggers[category] {
                osLogger = existing
            } else {
                let created = os.Logger(subsystem: AppConstants.bundleID, category: category)
                self.osLoggers[category] = created
                osLogger = created
            }
            print("[\(ts)] \(safeMessage)")
            fflush(stdout)
            osLogger.log("\(safeMessage, privacy: .public)")
        }
    }

    public func flush() {
        logQueue.sync {}
    }
}
