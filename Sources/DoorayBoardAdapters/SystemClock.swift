import DoorayBoardCore
import Foundation

public struct SystemClock: ClockPort {
    public init() {}

    public func now() -> Date {
        Date()
    }
}

public struct SystemMonotonicClock: MonotonicClockPort {
    private let origin = ContinuousClock.now

    public init() {}

    public func elapsed() -> Duration {
        origin.duration(to: .now)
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
    private let longDelaysUseWallClock: Bool

    public convenience init(queue: DispatchQueue = .main) {
        self.init(queue: queue, longDelaysUseWallClock: true)
    }

    init(queue: DispatchQueue, longDelaysUseWallClock: Bool) {
        self.queue = queue
        self.longDelaysUseWallClock = longDelaysUseWallClock
    }

    @discardableResult
    public func scheduleOnce(
        after delay: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let item = DispatchWorkItem(block: action)
        let clampedDelay = max(0, delay)
        if longDelaysUseWallClock && clampedDelay >= 30.0 {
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

