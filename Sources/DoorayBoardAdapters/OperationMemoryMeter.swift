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

    private static func graphicsKiB() -> UInt64? {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS,
              let offset = MemoryLayout<task_vm_info_data_t>.offset(of: \.ledger_tag_graphics_footprint_compressed),
              Int(count) * MemoryLayout<integer_t>.stride >= offset + MemoryLayout<Int64>.size,
              info.ledger_tag_graphics_footprint >= 0, info.ledger_tag_graphics_footprint_compressed >= 0 else { return nil }
        return (UInt64(info.ledger_tag_graphics_footprint) + UInt64(info.ledger_tag_graphics_footprint_compressed)) / 1024
    }

    // All access is under lock until the interval is removed at completion.
    private final class Interval {
        let start: UInt64
        let operation: MemoryOperation
        let emit: @Sendable (LogEvent) -> Void
        let before: Reading?
        var maximum: UInt64
        var samples: Int
        var overlap: Bool
        var graphicsBefore: UInt64?
        var graphicsAfter: UInt64?
        var graphicsMax: UInt64?
        var graphicsAtMax: UInt64?
        var maxAt: UInt64 = 0
        var isPlacement: Bool { operation == .boardFullScreenSettle || operation == .boardWindowSettle }

        init(_ reading: Reading?, overlap: Bool, start: UInt64, operation: MemoryOperation,
             emit: @escaping @Sendable (LogEvent) -> Void) {
            self.start = start
            self.operation = operation
            self.emit = emit
            before = reading
            maximum = reading?.footprintKiB ?? 0
            samples = reading == nil ? 0 : 1
            self.overlap = overlap
        }
    }

    private let lock = NSLock()
    private let scheduler: any SchedulerPort
    private let read: @Sendable () -> Reading?
    private let uptime: @Sendable () -> UInt64
    private let graphics: @Sendable () -> UInt64?
    private static let placementDuration: UInt64 = 3_000_000_000
    private static let lifetime: UInt64 = 60_000_000_000
    private var timer: (any SchedulerToken)?
    private var active: [UInt64: Interval] = [:]
    private var nextID: UInt64 = 0

    init(scheduler: any SchedulerPort = DispatchScheduler(queue: .global(qos: .utility)),
         uptime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         graphics: @escaping @Sendable () -> UInt64? = OperationMemoryMeter.graphicsKiB,
         read: @escaping @Sendable () -> Reading? = Reading.current) {
        self.scheduler = scheduler
        self.uptime = uptime
        self.graphics = graphics
        self.read = read
    }

    deinit { timer?.cancel() }

    func begin(_ operation: MemoryOperation, emit: @escaping @Sendable (LogEvent) -> Void) -> (@Sendable () -> Void)? {
        let id: UInt64? = lock.withLock {
            guard active.count < 32 else { return nil }
            nextID &+= 1
            let before = sampleLocked()
            for interval in active.values { interval.overlap = true }
            let interval = Interval(before, overlap: !active.isEmpty, start: uptime(), operation: operation, emit: emit)
            if interval.isPlacement {
                let value = graphics()
                interval.graphicsBefore = value
                interval.graphicsMax = value
                interval.graphicsAtMax = value
            }
            active[nextID] = interval
            if timer == nil {
                timer = scheduler.scheduleRepeating(interval: 0.1) { [weak self] in
                    self?.tick()
                }
            }
            return nextID
        }
        guard let id else {
            emit(LogEvent("memory", "skipped", level: .warning, fields: [
                "operation": .code(operation.rawValue), "pid": .number(getpid()), "reason": "capacity",
            ]))
            return nil
        }
        return { [weak self] in self?.finish(id) }
    }

    private func tick() {
        // Cancellation is cooperative: a timed-out inference may never return.
        let expired: [UInt64] = lock.withLock {
            guard !active.isEmpty else { return [] }
            _ = sampleLocked()
            let now = uptime()
            return active.compactMap { id, interval in
                let duration = interval.isPlacement ? Self.placementDuration : Self.lifetime
                return now - interval.start >= duration ? id : nil
            }
        }
        for id in expired { finish(id) }
    }

    private func sampleLocked() -> Reading? {
        guard let reading = read() else { return nil }
        for interval in active.values {
            if interval.isPlacement {
                let value = graphics()
                interval.graphicsAfter = value
                if let value { interval.graphicsMax = max(interval.graphicsMax ?? 0, value) }
                if reading.footprintKiB > interval.maximum {
                    interval.maxAt = uptime() - interval.start
                    interval.graphicsAtMax = value
                }
            }
            interval.maximum = max(interval.maximum, reading.footprintKiB)
            interval.samples += 1
        }
        return reading
    }

    private func finish(_ id: UInt64) {
        let (interval, after, end): (Interval?, Reading?, UInt64) = lock.withLock {
            guard active[id] != nil else { return (nil, nil, 0) }
            let after = sampleLocked()
            let end = uptime()
            let interval = active.removeValue(forKey: id)
            if active.isEmpty {
                timer?.cancel()
                timer = nil
            }
            return (interval, after, end)
        }
        guard let interval else { return }
        var fields: [String: LogValue] = [
            "operation": .code(interval.operation.rawValue), "pid": .number(getpid()), "interval": .number(id),
            "durationUs": .number((end - interval.start) / 1000), "samples": .number(interval.samples),
            "overlap": .bool(interval.overlap),
        ]
        guard let before = interval.before, let after else {
            interval.emit(LogEvent("memory", "unavailable", level: .warning, fields: fields))
            return
        }
        if interval.isPlacement {
            fields["graphicsBeforeKiB"] = .number(interval.graphicsBefore)
            fields["graphicsAfterKiB"] = .number(interval.graphicsAfter)
            fields["graphicsMaxKiB"] = .number(interval.graphicsMax)
            fields["graphicsAtMaxKiB"] = .number(interval.graphicsAtMax)
            fields["sampleMaxAtUs"] = .number(interval.maxAt / 1000)
        }
        fields["beforeKiB"] = .number(before.footprintKiB)
        fields["afterKiB"] = .number(after.footprintKiB)
        fields["deltaKiB"] = .number(Int64(after.footprintKiB) - Int64(before.footprintKiB))
        fields["sampleMaxKiB"] = .number(interval.maximum)
        fields["rssBeforeKiB"] = .number(before.rssKiB)
        fields["rssAfterKiB"] = .number(after.rssKiB)
        fields["processPeakBeforeKiB"] = .number(before.processPeakKiB)
        fields["processPeakAfterKiB"] = .number(after.processPeakKiB)
        if interval.isPlacement, end - interval.start < Self.placementDuration {
            interval.emit(LogEvent("memory", "interrupted", level: .debug, fields: fields))
            return
        }
        let expired = end - interval.start >= Self.lifetime
        interval.emit(LogEvent("memory", expired ? "expired" : "interval", level: expired ? .warning : .debug, fields: fields))
    }
}
