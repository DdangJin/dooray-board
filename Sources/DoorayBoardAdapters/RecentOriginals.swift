import DoorayBoardCore
import Foundation

/// Keeps recently received messages as they were sent, in memory only.
///
/// Dooray replaces an edited row's text and drops a deleted row from the room's log. A notification delivered
/// before the change can then match nothing, so its room, link and read position would stay unknown.
final class RecentOriginals: @unchecked Sendable {
    // Long enough to identify a delivery, including the retries after a failed request.
    static let retention: TimeInterval = 600
    static let limit = 400
    /// Holds an edited row's latest text once `text` is restored.
    static let latestTextKey = "doorayboard.latestText"
    private static let maxTextBytes = 32_768

    private struct Key: Hashable {
        let channelId: String
        let seq: Int64
    }

    private struct Original {
        let row: [String: Any]
        let receivedAt: TimeInterval
        var isDeleted = false
    }

    private let uptime: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var originals: [Key: Original] = [:]
    // Oldest first.
    private var order: [Key] = []

    init(uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
    }

    func record(_ row: [String: Any], channelId: String, seq: Int64) {
        guard let text = row["text"] as? String, text.utf8.count <= Self.maxTextBytes else { return }
        let key = Key(channelId: channelId, seq: seq)
        lock.withLock {
            guard originals[key] == nil else { return }
            originals[key] = Original(row: row, receivedAt: uptime())
            order.append(key)
            pruneLocked()
        }
    }

    func markDeleted(channelId: String, seq: Int64) {
        lock.withLock { originals[Key(channelId: channelId, seq: seq)]?.isDeleted = true }
    }

    /// Returns the page as it stood when its messages were delivered.
    func restore(_ logs: [[String: Any]], channelId: String, hasPrev: Bool) -> [[String: Any]] {
        lock.withLock {
            pruneLocked()
            guard order.contains(where: { $0.channelId == channelId }) else { return logs }
            var rows = logs.map { restoringTextLocked(of: $0, channelId: channelId) }
            let listed = Set(rows.compactMap { DoorayChannelLogEntry.positiveSequence(in: $0) })
            let oldest = listed.min()
            for key in order where key.channelId == channelId && !listed.contains(key.seq) {
                // A row older than the page would suggest that the page reaches back that far.
                guard let original = originals[key], original.isDeleted,
                      !hasPrev || oldest.map({ key.seq > $0 }) == true else { continue }
                let index = rows.firstIndex { DoorayChannelLogEntry.positiveSequence(in: $0).map { $0 > key.seq } == true }
                rows.insert(original.row.merging(["flags": 1]) { $1 }, at: index ?? rows.endIndex)
            }
            return rows
        }
    }

    func restoringText(of row: [String: Any], channelId: String) -> [String: Any] {
        lock.withLock { restoringTextLocked(of: row, channelId: channelId) }
    }

    func removeAll() {
        lock.withLock {
            originals.removeAll()
            order.removeAll()
        }
    }

    private func restoringTextLocked(of row: [String: Any], channelId: String) -> [String: Any] {
        guard ServerLogContent.isEdited(row) || ServerLogContent.isDeleted(row), let seq = DoorayChannelLogEntry.positiveSequence(in: row),
              let original = originals[Key(channelId: channelId, seq: seq)]?.row, let text = original["text"] else { return row }
        var row = row
        row[Self.latestTextKey] = row["text"]
        row["text"] = text
        row["texts"] = original["texts"]
        return row
    }

    private func pruneLocked() {
        let expiry = uptime() - Self.retention
        let kept = order.firstIndex { originals[$0].map { $0.receivedAt >= expiry } == true } ?? order.endIndex
        let removed = max(kept, order.count - Self.limit)
        guard removed > 0 else { return }
        for key in order.prefix(removed) { originals.removeValue(forKey: key) }
        order.removeFirst(removed)
    }
}
