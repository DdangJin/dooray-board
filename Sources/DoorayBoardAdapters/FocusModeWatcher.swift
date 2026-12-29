import CoreFoundation
import Darwin
import DoorayBoardCore
import Foundation

public final class FocusModeWatcher: @unchecked Sendable, FocusModeWatcherPort {
    private let dndDirPath: String
    private let assertionsPath: String
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?

    private let focusQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.focus", qos: .utility)
    private let focusQueueKey = DispatchSpecificKey<Bool>()
    private lazy var dirMonitor = DirectoryEventMonitor(
        path: dndDirPath,
        queue: focusQueue,
        onEvent: { [weak self] in
            self?.checkNowLocked()
        }
    )
    private lazy var fileMonitor = FileEventMonitor(
        path: assertionsPath,
        queue: focusQueue,
        onEvent: { [weak self] in
            self?.checkNowLocked()
        }
    )

    // A callback handed off to focusQueue can arrive after its token was cancelled.
    private struct ReadTimer {
        var token: (any SchedulerToken)?
        private(set) var generation: UInt64 = 0

        mutating func cancel() {
            token?.cancel()
            token = nil
            generation &+= 1
        }

        mutating func consume(generation expected: UInt64) -> Bool {
            guard generation == expected, token != nil else { return false }
            token = nil
            generation &+= 1
            return true
        }
    }

    private var expiryTimer = ReadTimer()
    private var parseRetryTimer = ReadTimer()
    private var fallbackPollToken: (any SchedulerToken)?
    private var lastAssertionsStat: StatSnapshot?
    private var activeEndDate: Date?
    private var isRunning = false
    private var isSyncEnabled = true
    private var isDisplaySleeping = false
    private var isUsingKqueueMode = false
    private var hasConfirmedInitialState = false

    public var isUsingKqueueModeForTesting: Bool {
        focusQueue.sync { isUsingKqueueMode }
    }

    private let stateLock = NSLock()
    private var observation = FocusModeObservation(isActive: false, deactivationCount: 0)
    private var _onFocusStateChanged: (@Sendable (Bool) -> Void)?

    public var focusObservation: FocusModeObservation {
        stateLock.lock()
        defer { stateLock.unlock() }
        return observation
    }

    public var onFocusStateChanged: (@Sendable (Bool) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onFocusStateChanged
        }
        set {
            stateLock.lock()
            _onFocusStateChanged = newValue
            stateLock.unlock()
        }
    }

    public var isAccessDenied: Bool { Self.readFocusState(at: assertionsPath, now: clock.now()) == .noAccess }

    public init(
        dndDirPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.dndDirRelativePath),
        assertionsPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.dndAssertionsRelativePath),
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main
    ) {
        self.dndDirPath = dndDirPath
        self.assertionsPath = assertionsPath
        self.clock = clock
        self.callbackQueue = callbackQueue
        self.logger = logger
        self.focusQueue.setSpecific(key: focusQueueKey, value: true)
        self.scheduler = scheduler ?? DispatchScheduler(queue: focusQueue)
    }

    deinit {
        stopLocked()
    }

    public static func parseAssertionsData(_ data: Data, now: Date = Date()) -> FocusReadResult {
        let nowRef = now.timeIntervalSinceReferenceDate
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["data"] as? [[String: Any]] else {
            return .transientParseError
        }
        var lastEndRef = nowRef
        var hasIndefiniteAssertion = false
        for entry in entries {
            guard let records = entry["storeAssertionRecords"] as? [[String: Any]] else {
                return .transientParseError
            }
            for record in records {
                guard let rawDetails = record["assertionDetails"] else {
                    hasIndefiniteAssertion = true
                    continue
                }
                guard let details = rawDetails as? [String: Any] else { return .transientParseError }
                guard let rawEnd = details["assertionDetailsUserVisibleEndDate"] else {
                    hasIndefiniteAssertion = true
                    continue
                }
                guard let end = rawEnd as? NSNumber,
                      CFGetTypeID(end) != CFBooleanGetTypeID(),
                      end.doubleValue.isFinite else {
                    return .transientParseError
                }
                lastEndRef = max(lastEndRef, end.doubleValue)
            }
        }
        if hasIndefiniteAssertion { return .active(endDate: nil) }
        // Focus remains active until the last timed assertion ends.
        guard lastEndRef > nowRef else { return .inactive }
        return .active(endDate: Date(timeIntervalSinceReferenceDate: lastEndRef))
    }

    public static func readFocusState(at path: String, now: Date = Date()) -> FocusReadResult {
        let url = URL(fileURLWithPath: path)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let err as NSError {
            if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError)
                || (err.domain == NSPOSIXErrorDomain && err.code == Int(ENOENT)) {
                return .inactive
            }
            if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError)
                || (err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES))) {
                return .noAccess
            }
            return .transientParseError
        }
        return parseAssertionsData(data, now: now)
    }

    public func start() {
        focusQueue.sync {
            isRunning = true
            dirMonitor.start()
            fileMonitor.start()
            checkNowLocked(forceRead: true)
            scheduleFallbackTimerIfNeededLocked()
        }
    }

    public func stop() {
        focusQueue.sync {
            self.stopLocked()
        }
    }

    private func stopLocked() {
        isRunning = false
        parseRetryTimer.cancel()
        expiryTimer.cancel()
        fallbackPollToken?.cancel()
        fallbackPollToken = nil
        fileMonitor.stop()
        dirMonitor.stop()
    }

    private func scheduleFallbackTimerIfNeededLocked() {
        guard isRunning, isSyncEnabled else {
            fallbackPollToken?.cancel()
            fallbackPollToken = nil
            return
        }
        let fileExists = StatSnapshot.capture(path: assertionsPath).exists
        let hasKqueue = dirMonitor.isWatching && (fileMonitor.isWatching || !fileExists)
        isUsingKqueueMode = hasKqueue
        if hasKqueue || isDisplaySleeping {
            fallbackPollToken?.cancel()
            fallbackPollToken = nil
            return
        }
        guard fallbackPollToken == nil else { return }
        fallbackPollToken = scheduler.scheduleRepeating(interval: 30.0) { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.focusQueueKey) == true {
                self.checkNowLocked(forceRead: false)
            } else {
                self.focusQueue.async { [weak self] in
                    self?.checkNowLocked(forceRead: false)
                }
            }
        }
    }

    public func setSyncEnabled(_ enabled: Bool) {
        focusQueue.async { [weak self] in
            guard let self, self.isSyncEnabled != enabled else { return }
            self.isSyncEnabled = enabled
            if !enabled {
                self.fallbackPollToken?.cancel()
                self.fallbackPollToken = nil
                self.expiryTimer.cancel()
                self.parseRetryTimer.cancel()
            } else if self.isRunning {
                self.checkNowLocked(forceRead: true)
                self.scheduleFallbackTimerIfNeededLocked()
            }
        }
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        focusQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            self.scheduleFallbackTimerIfNeededLocked()
            if !sleeping {
                self.checkNowLocked(forceRead: false)
            }
        }
    }

    public func checkNow() {
        focusQueue.async { [weak self] in
            self?.checkNowLocked(forceRead: true)
        }
    }

    public func checkIfChanged() {
        focusQueue.async { [weak self] in
            self?.checkNowLocked(forceRead: false)
        }
    }

    public func refreshFocusState() -> Bool {
        focusQueue.sync {
            checkNowLocked(forceRead: true)
            return isFocusActive
        }
    }

    public func checkNowForTesting() {
        _ = refreshFocusState()
    }

    public func syncForTesting() {
        focusQueue.sync {}
    }

    private func scheduleReadTimerLocked(
        after delay: TimeInterval, action: @escaping @Sendable (FocusModeWatcher) -> Void
    ) -> any SchedulerToken {
        scheduler.scheduleOnce(after: delay) { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.focusQueueKey) == true {
                action(self)
            } else {
                self.focusQueue.async { [weak self] in
                    guard let self else { return }
                    action(self)
                }
            }
        }
    }

    private func scheduleExpiryTimerLocked(for endDate: Date?) {
        expiryTimer.cancel()
        activeEndDate = endDate
        guard isRunning, let endDate else { return }
        let delay = max(0.2, endDate.timeIntervalSince(clock.now()) + 0.5)
        let generation = expiryTimer.generation
        expiryTimer.token = scheduleReadTimerLocked(after: delay) { watcher in
            guard watcher.expiryTimer.consume(generation: generation) else { return }
            watcher.checkNowLocked(forceRead: true)
        }
    }

    private func checkNowLocked(allowRetry: Bool = true, forceRead: Bool = false) {
        guard isRunning, isSyncEnabled else { return }
        let currentStat = StatSnapshot.capture(path: assertionsPath)
        if !dirMonitor.isWatching {
            dirMonitor.ensureWatching()
        }
        if currentStat.exists && !fileMonitor.isWatching {
            fileMonitor.ensureWatching()
        }
        let nowKqueue = dirMonitor.isWatching && (fileMonitor.isWatching || !currentStat.exists)
        if nowKqueue != isUsingKqueueMode {
            scheduleFallbackTimerIfNeededLocked()
        }
        let now = clock.now()
        let endDateExpired = activeEndDate.map { now >= $0 } ?? false
        if !forceRead,
           !endDateExpired,
           hasConfirmedInitialState,
           let lastAssertionsStat,
           lastAssertionsStat == currentStat,
           parseRetryTimer.token == nil,
           // The content signature does not include permission changes.
           (!currentStat.exists || access(assertionsPath, R_OK) == 0) {
            return
        }
        let state = Self.readFocusState(at: assertionsPath, now: now)
        let active: Bool
        var confirmedRead = false
        switch state {
        case .active(let endDate):
            lastAssertionsStat = currentStat
            parseRetryTimer.cancel()
            scheduleExpiryTimerLocked(for: endDate)
            active = true
            confirmedRead = true
        case .inactive:
            lastAssertionsStat = currentStat
            parseRetryTimer.cancel()
            scheduleExpiryTimerLocked(for: nil)
            active = false
            confirmedRead = true
        case .noAccess:
            lastAssertionsStat = nil
            parseRetryTimer.cancel()
            scheduleExpiryTimerLocked(for: nil)
            active = false
        case .transientParseError:
            lastAssertionsStat = nil
            // The timer can fire early after a wall-clock rollback, or be cancelled while sync is off.
            // Neither invalidates a still-future deadline from the last confirmed assertions.
            if expiryTimer.token == nil, !endDateExpired, let activeEndDate {
                scheduleExpiryTimerLocked(for: activeEndDate)
            }
            if allowRetry && parseRetryTimer.token == nil {
                let generation = parseRetryTimer.generation
                parseRetryTimer.token = scheduleReadTimerLocked(after: 0.25) { watcher in
                    guard watcher.parseRetryTimer.consume(generation: generation) else { return }
                    watcher.checkNowLocked(allowRetry: false, forceRead: true)
                }
            }
            // Keep a still-valid assertion through a failed read. After the retry,
            // an assertion with a known end date can no longer keep Focus active.
            guard !allowRetry, endDateExpired else { return }
            scheduleExpiryTimerLocked(for: nil)
            active = false
        }

        let isFirstConfirmedInactive = confirmedRead && !hasConfirmedInitialState && !active
        if confirmedRead {
            hasConfirmedInitialState = true
        }

        stateLock.lock()
        let changed = observation.isActive != active
        if changed || isFirstConfirmedInactive {
            observation = FocusModeObservation(
                isActive: active, deactivationCount: observation.deactivationCount &+ (active ? 0 : 1)
            )
        }
        let handler = _onFocusStateChanged
        stateLock.unlock()

        if changed {
            logger?.log("focus", "stateChanged", fields: ["active": .bool(active)])
        }
        if changed || isFirstConfirmedInactive, let handler {
            if let callbackQueue {
                callbackQueue.async {
                    handler(active)
                }
            } else {
                handler(active)
            }
        }
    }
}
