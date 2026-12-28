import Darwin
import DoorayBoardCore

/// Machine-wide load, read only when something has already failed.
enum SystemLoad {
    static func logFields() -> [String: LogValue] {
        var load = 0.0
        let hasLoad = getloadavg(&load, 1) == 1
        return [
            "load1m": .number(hasLoad ? Int(load.rounded()) : nil),
            "cores": .number(read("hw.logicalcpu", into: Int32())),
            "swapUsedMiB": .number(read("vm.swapusage", into: xsw_usage()).map { $0.xsu_used / 1_048_576 }),
            "memoryPressure": pressureLabel(read("kern.memorystatus_vm_pressure_level", into: Int32()))
        ]
    }

    private static func pressureLabel(_ level: Int32?) -> LogValue {
        switch level {
        case 1: "normal"
        case 2: "warning"
        case 4: "critical"
        default: "unknown"
        }
    }

    private static func read<T: BitwiseCopyable>(_ name: String, into empty: T) -> T? {
        var value = empty
        var size = MemoryLayout<T>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 && size == MemoryLayout<T>.size ? value : nil
    }
}
