import Darwin
import DoorayBoardCore
import Foundation

final class OperationMemoryMeter: @unchecked Sendable {
    struct Reading: Sendable {
        let footprintKiB: UInt64
        let rssKiB: UInt64
        let processPeakKiB: UInt64

        static func current() -> Self? {
            var usage = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            guard result == 0 else { return nil }
            return Self(footprintKiB: usage.ri_phys_footprint / 1024, rssKiB: usage.ri_resident_size / 1024,
                        processPeakKiB: usage.ri_lifetime_max_phys_footprint / 1024)
        }
    }

    // All access is under lock until the interval is removed at completion.
    private final class Interval {
        let start = DispatchTime.now().uptimeNanoseconds
        let before: Reading?
        var maximum: UInt64
        var samples: Int
        var overlap: Bool

        init(_ reading: Reading?, overlap: Bool) {
            before = reading
            maximum = reading?.footprintKiB ?? 0
            samples = reading == nil ? 0 : 1
            self.overlap = overlap
        }
    }

    private let lock = NSLock()
    private let scheduler: any SchedulerPort
    private let read: @Sendable () -> Reading?
    private var timer: (any SchedulerToken)?
    private var active: [UInt64: Interval] = [:]
    private var nextID: UInt64 = 0

    init(scheduler: any SchedulerPort = DispatchScheduler(queue: .global(qos: .utility)),
         read: @escaping @Sendable () -> Reading? = Reading.current) {
        self.scheduler = scheduler
        self.read = read
    }

    deinit { timer?.cancel() }

    func begin(_ operation: MemoryOperation, emit: @escaping @Sendable (LogEvent) -> Void) -> @Sendable () -> Void {
        let id = lock.withLock {
            nextID &+= 1
            let before = sampleLocked()
            for interval in active.values { interval.overlap = true }
            active[nextID] = Interval(before, overlap: !active.isEmpty)
            if timer == nil {
                timer = scheduler.scheduleRepeating(interval: 0.1) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock { if !self.active.isEmpty { _ = self.sampleLocked() } }
                }
            }
            return nextID
        }
        return { [weak self] in
            if let event = self?.finish(id, operation: operation) { emit(event) }
        }
    }

    private func sampleLocked() -> Reading? {
        guard let reading = read() else { return nil }
        for interval in active.values {
            interval.maximum = max(interval.maximum, reading.footprintKiB)
            interval.samples += 1
        }
        return reading
    }

    private func finish(_ id: UInt64, operation: MemoryOperation) -> LogEvent? {
        let (interval, after, end) = lock.withLock {
            let after = sampleLocked()
            let end = DispatchTime.now().uptimeNanoseconds
            let interval = active.removeValue(forKey: id)
            if active.isEmpty {
                timer?.cancel()
                timer = nil
            }
            return (interval, after, end)
        }
        guard let interval else { return nil }
        var fields: [String: LogValue] = [
            "operation": .code(operation.rawValue), "pid": .number(getpid()), "interval": .number(id),
            "durationUs": .number((end - interval.start) / 1000), "samples": .number(interval.samples),
            "overlap": .bool(interval.overlap),
        ]
        guard let before = interval.before, let after else {
            return LogEvent("memory", "unavailable", level: .warning, fields: fields)
        }
        fields["beforeKiB"] = .number(before.footprintKiB)
        fields["afterKiB"] = .number(after.footprintKiB)
        fields["deltaKiB"] = .number(Int64(after.footprintKiB) - Int64(before.footprintKiB))
        fields["sampleMaxKiB"] = .number(interval.maximum)
        fields["rssBeforeKiB"] = .number(before.rssKiB)
        fields["rssAfterKiB"] = .number(after.rssKiB)
        fields["processPeakBeforeKiB"] = .number(before.processPeakKiB)
        fields["processPeakAfterKiB"] = .number(after.processPeakKiB)
        return LogEvent("memory", "interval", level: .debug, fields: fields)
    }
}
