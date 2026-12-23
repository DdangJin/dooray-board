import Foundation

/// How far the user has read one room.
public struct RoomReadReceipt: Equatable, Sendable {
    public let channelId: String
    public let through: Int64
    /// OS deliveries carry no sequence. Only those delivered by this time are known to be read; `nil` proves nothing.
    public let unsequencedThrough: Date?

    public init(channelId: String, through: Int64, unsequencedThrough: Date?) {
        self.channelId = channelId
        self.through = through
        self.unsequencedThrough = unsequencedThrough
    }
}

/// Which source can currently retire cards for rooms read in Messenger.
public enum ReadSyncSource: String, Sendable {
    case notRunning, server, messengerLog, serverAndMessengerLog, stopped

    public static func resolve(
        isRunning: Bool, messengerLogExists: Bool, latestSocketEvent: String?, latestDirectoryEvent: String?
    ) -> ReadSyncSource {
        guard isRunning else { return .notRunning }
        func isEvent(_ line: String?, _ names: String...) -> Bool {
            guard let line else { return false }
            return names.contains { name in line.split(separator: " ").contains("event=\(name)") }
        }
        // The heartbeat outlives a directory result in the log, so only a recorded failure disproves it.
        let server = isEvent(latestSocketEvent, "connected", "pong") && !isEvent(latestDirectoryEvent, "directoryFailed")
        switch (server, messengerLogExists) {
        case (true, true): return .serverAndMessengerLog
        case (true, false): return .server
        case (false, true): return .messengerLog
        case (false, false): return .stopped
        }
    }
}
