import DoorayBoardCore
import Foundation

final class FakeClock: @unchecked Sendable, ClockPort {
    private let lock = NSLock()
    private var currentDate: Date
    private var elapsed: Duration = .zero

    init(initialDate: Date = Date(timeIntervalSince1970: 1_796_173_200)) {
        self.currentDate = initialDate
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return currentDate
    }

    func elapsedTime() -> Duration {
        lock.lock()
        defer { lock.unlock() }
        return elapsed
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        currentDate = currentDate.addingTimeInterval(seconds)
        elapsed += .seconds(max(0, seconds))
        lock.unlock()
    }

    func set(_ date: Date, advancingElapsedTime: Bool = false) {
        lock.lock()
        if advancingElapsedTime { elapsed += .seconds(max(0, date.timeIntervalSince(currentDate))) }
        currentDate = date
        lock.unlock()
    }
}

struct FakeCalendar: CalendarPort {
    let calendar: Calendar

    init(timeZoneIdentifier: String = "Asia/Seoul") {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 9 * 3600)!
        self.calendar = cal
    }
}

final class FakeScheduler: @unchecked Sendable, SchedulerPort {
    private final class Token: @unchecked Sendable, SchedulerToken {
        private let onCancel: @Sendable () -> Void

        init(onCancel: @escaping @Sendable () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            onCancel()
        }
    }

    struct Entry: Sendable {
        let id: UUID
        var fireAt: Date
        let interval: TimeInterval?
        let action: @Sendable () -> Void
        var isCancelled: Bool
    }

    private let lock = NSLock()
    private let clock: FakeClock
    private var entries: [Entry] = []

    init(clock: FakeClock) {
        self.clock = clock
    }

    @discardableResult
    func scheduleOnce(
        after delay: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let id = UUID()
        let entry = Entry(
            id: id,
            fireAt: clock.now().addingTimeInterval(max(0, delay)),
            interval: nil,
            action: action,
            isCancelled: false
        )
        lock.lock()
        entries.append(entry)
        lock.unlock()
        return Token { [weak self] in
            self?.cancel(id: id)
        }
    }

    @discardableResult
    func scheduleRepeating(
        interval: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let id = UUID()
        let clamped = max(0.01, interval)
        let entry = Entry(
            id: id,
            fireAt: clock.now().addingTimeInterval(clamped),
            interval: clamped,
            action: action,
            isCancelled: false
        )
        lock.lock()
        entries.append(entry)
        lock.unlock()
        return Token { [weak self] in
            self?.cancel(id: id)
        }
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { !$0.isCancelled }.count
    }

    func advance(by seconds: TimeInterval) {
        let target = clock.now().addingTimeInterval(seconds)
        advance(to: target)
    }

    func advance(to targetDate: Date) {
        while true {
            lock.lock()
            let nextIndex = entries.indices
                .filter { !entries[$0].isCancelled && entries[$0].fireAt <= targetDate }
                .min(by: { entries[$0].fireAt < entries[$1].fireAt })
            guard let idx = nextIndex else {
                lock.unlock()
                break
            }
            let item = entries[idx]
            if let interval = item.interval {
                entries[idx].fireAt = item.fireAt.addingTimeInterval(interval)
            } else {
                entries[idx].isCancelled = true
            }
            let fireTime = item.fireAt
            lock.unlock()

            clock.set(fireTime, advancingElapsedTime: true)
            item.action()
        }
        clock.set(targetDate, advancingElapsedTime: true)
    }

    private func cancel(id: UUID) {
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].isCancelled = true
        }
        lock.unlock()
    }
}

/// Sequences for fixtures that do not care which one they use. Later messages get larger ones;
/// a repeated sequence in one room would be the same message.
enum ServerFixture {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var sequence: Int64 = 0
    }

    private static let state = State()

    static func nextSequence() -> Int64 {
        state.lock.withLock {
            state.sequence += 1
            return state.sequence
        }
    }
}

enum RoomRuleFixture {
    static let accountDiscriminator = String(repeating: "a", count: 64)

    static func key(_ channelId: String) -> String {
        RoomRuleTarget.accountKey(channelId, accountDiscriminator: accountDiscriminator)
    }

    static func target(_ channelId: String) -> RoomRuleTarget {
        RoomRuleTarget(key: key(channelId))!
    }

    static func scoped(_ notification: DoorayNotification) -> DoorayNotification {
        var item = notification
        item.accountDiscriminator = accountDiscriminator
        return item
    }

    final class Directory: RoomDirectoryPort {
        var onRoomsRead: (@Sendable ([RoomReadReceipt], String?, UInt64, Bool) -> Void)?
        let ruleRooms: [RoomRuleOption]

        init(channelId: String, title: String) {
            ruleRooms = [RoomRuleOption(key: RoomRuleFixture.key(channelId), title: title)]
        }

        func simulateRead() -> SimulatedChannelRead? { nil }
    }
}

final class InMemorySettingsStore: @unchecked Sendable, SettingsStorePort {
    private let lock = NSLock()
    private var snapshot: SettingsSnapshot

    init(initial: SettingsSnapshot = SettingsSnapshot()) {
        self.snapshot = initial
    }

    func load() -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func save(_ snapshot: SettingsSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    @discardableResult
    func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
        lock.lock()
        mutate(&snapshot)
        let copy = snapshot
        lock.unlock()
        return copy
    }
}

final class StubLogger: @unchecked Sendable, LoggerPort {
    private let lock = NSLock()
    private var entries: [String] = []

    func log(_ event: LogEvent) {
        lock.withLock { entries.append(event.message) }
    }

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
