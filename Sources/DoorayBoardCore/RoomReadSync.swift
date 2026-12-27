import Foundation

/// How far the user has read one room.
public struct RoomReadReceipt: Equatable, Sendable {
    public let channelId: String
    /// `nil` means the server gave no sequence evidence; zero is a known cursor.
    public let through: Int64?
    /// OS deliveries carry no sequence. Only those delivered by this time are known to be read; `nil` proves nothing.
    public let unsequencedThrough: Date?

    public init(channelId: String, through: Int64?, unsequencedThrough: Date?) {
        self.channelId = channelId
        self.through = through
        self.unsequencedThrough = unsequencedThrough
    }
}

/// Retains evidence for every listed room, plus recent detail responses received between lists.
package struct RoomReadEvidence<Value> {
    // A listed room can have no evidence yet; it must not compete for space with unlisted details.
    private var directory: [String: Value?] = [:]
    private var details: [String: Value] = [:]
    private var detailOrder: [String] = []

    package init() {}

    package subscript(channelId: String) -> Value? {
        if let listed = directory[channelId] { return listed }
        return details[channelId]
    }

    package mutating func record(_ value: Value, for channelId: String) {
        if directory[channelId] != nil {
            directory.updateValue(value, forKey: channelId)
            return
        }
        if details.updateValue(value, forKey: channelId) != nil {
            detailOrder.removeAll { $0 == channelId }
        }
        detailOrder.append(channelId)
        if detailOrder.count > 256 {
            details.removeValue(forKey: detailOrder.removeFirst())
        }
    }

    package mutating func replaceDirectory(with rooms: [RoomReadReceipt]) {
        var listed: [String: Value?] = [:]
        listed.reserveCapacity(rooms.count)
        for room in rooms {
            listed.updateValue(self[room.channelId], forKey: room.channelId)
        }
        directory = listed
        details.removeAll()
        detailOrder.removeAll()
    }

    package mutating func invalidateValues() {
        directory = directory.mapValues { _ in nil }
        details.removeAll()
        detailOrder.removeAll()
    }
}

/// The size of the server's room list, and how many of its rooms no notification title can name.
public struct RoomDirectoryCounts: Equatable, Sendable {
    public let rooms: Int
    public let untitledRooms: Int
    public let unnamedDirect: Int

    /// Reads the counts from a `directoryLoaded` log record. No other record carries them.
    public init?(latestDirectoryEvent line: String?) {
        guard let line else { return nil }
        var isLoaded = false
        var counts: [Substring: Int] = [:]
        for token in line.split(separator: " ") {
            if token == "event=directoryLoaded" {
                isLoaded = true
            } else if let equals = token.firstIndex(of: "="), let count = Int(token[token.index(after: equals)...]) {
                counts[token[..<equals]] = count
            }
        }
        guard isLoaded, let rooms = counts["roomCount"], let untitledRooms = counts["untitledRooms"],
              let unnamedDirect = counts["unnamedDirect"] else { return nil }
        self.rooms = rooms
        self.untitledRooms = untitledRooms
        self.unnamedDirect = unnamedDirect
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
