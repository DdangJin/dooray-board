import DoorayBoardCore
import Foundation

/// Tells whether messages are arriving, from the socket and the room list together.
///
/// A connection normally comes back within a second, so a loss is reported only after it has lasted.
public final class ServerConnectionMonitor: ConnectionStatusPort, @unchecked Sendable {
    private static let grace: TimeInterval = 10

    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let lock = NSLock()
    private var status = ServerConnectionStatus.connecting
    private var attempt: UInt64 = 0
    private var graceTimer: (any SchedulerToken)?
    private var _onStatusChanged: (@Sendable (ServerConnectionStatus) -> Void)?

    public init(scheduler: (any SchedulerPort)? = nil, logger: (any LoggerPort)? = nil) {
        self.scheduler = scheduler ?? DispatchScheduler(queue: DispatchQueue(label: "io.github.ddangjin.dooray-board.connection-status", qos: .utility))
        self.logger = logger
    }

    public var currentStatus: ServerConnectionStatus { lock.withLock { status } }

    public var onStatusChanged: (@Sendable (ServerConnectionStatus) -> Void)? {
        get { lock.withLock { _onStatusChanged } }
        set { lock.withLock { _onStatusChanged = newValue } }
    }

    /// The socket starts, or an established connection was lost.
    func connecting() {
        lock.withLock {
            guard graceTimer == nil else { return }
            let attempt = attempt
            graceTimer = scheduler.scheduleOnce(after: Self.grace) { [weak self] in self?.graceEnded(attempt) }
        }
    }

    /// An attempt failed. Without a session no retry can succeed until the user signs in to Messenger.
    func failed(isSignedIn: Bool) {
        if !isSignedIn {
            update(to: .signedOut)
        } else if currentStatus == .signedOut {
            update(to: .reconnecting)
        }
    }

    /// The socket is off on purpose while the display sleeps. The status stays as it was.
    func paused() {
        lock.withLock { cancelGraceLocked() }
    }

    func ready(hasRoomSettings: Bool) {
        update(to: hasRoomSettings ? .connected : .limited)
    }

    private func graceEnded(_ attempt: UInt64) {
        guard lock.withLock({ self.attempt == attempt && status != .signedOut }) else { return }
        update(to: .reconnecting)
    }

    private func update(to newStatus: ServerConnectionStatus) {
        let handler = lock.withLock { () -> (@Sendable (ServerConnectionStatus) -> Void)? in
            cancelGraceLocked()
            guard status != newStatus else { return nil }
            status = newStatus
            // Recorded under the lock, so that the last record is the current status.
            logger?.log("connection", "status", level: newStatus.needsAttention ? .warning : .info, fields: ["state": .code(newStatus.rawValue)])
            return _onStatusChanged
        }
        handler?(newStatus)
    }

    private func cancelGraceLocked() {
        attempt &+= 1
        graceTimer?.cancel()
        graceTimer = nil
    }
}
