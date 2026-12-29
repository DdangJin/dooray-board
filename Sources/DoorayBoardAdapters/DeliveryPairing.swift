import DoorayBoardCore
import Foundation

/// Matches macOS notifications with the server messages they announce, for rooms and threads alike. Memory only.
///
/// A macOS notification carries a title and text but no ID. The server message carries the ID and arrives first,
/// so the notification normally only has to find a message that was already shown.
public final class DeliveryPairing: @unchecked Sendable, DeliveryPairingPort {
    struct ServerMessage: Sendable {
        let notification: DoorayNotification
        /// The same message in the other languages Messenger may announce it in.
        let alternateBodies: [String]
        let isDirect: Bool

        /// The message as evidence for a delivery that is already classified. Only its identity is new.
        func identifying(_ delivery: DoorayNotification) -> DoorayNotification {
            var message = notification
            message.queuedMentionClassification = nil
            if !message.hasDirectMemberMention { message.priority = delivery.priority }
            return message
        }
    }

    /// A message the notification rule kept off the board. Its text is fetched only if a delivery contradicts the rule.
    struct Suppressed: Equatable, Sendable {
        let channelId: String
        let seq: Int64
        let at: Date
        let reason: String
        let tenantHost: String?
        let accountGeneration: UInt64?
        var viewerId: String?
        var isDirect = false
        var thread: ThreadIdentity?
    }

    /// False for messages held back for other causes, such as an unknown sender. macOS is expected to announce those.
    static func isRuleDecision(_ reason: String) -> Bool {
        reason == "read" || MessengerNotificationRule.Suppression(rawValue: reason) != nil
    }

    private struct Emitted {
        let message: ServerMessage
        let recordedAt: Date
        // A message announces itself once, so a second delivery with the same text belongs to another message.
        var delivery: DoorayNotification?
    }

    private struct Counts {
        var emitted = 0
        var paired = 0
        var ruleMiss = 0
        var unpaired = 0
        var isEmpty: Bool { emitted == 0 && paired == 0 && ruleMiss == 0 && unpaired == 0 }
    }

    /// A delivery and the server's record of it are stamped by different clocks.
    static let matchWindow: TimeInterval = 5
    private static let messageRetention: TimeInterval = 120
    private static let deliveryRetention: TimeInterval = 4 * 3_600
    private static let maxEmitted = 64
    private static let maxSuppressed = 256
    private static let maxDeliveries = 200
    private static let summaryInterval: TimeInterval = 600

    private let clock: any ClockPort
    private let logger: (any LoggerPort)?
    private let lock = NSLock()
    private var emitted: [Emitted] = []
    private var suppressed: [Suppressed] = []
    private var deliveries: [DoorayNotification] = []
    private var counts = Counts()
    private var countedSince: Date

    public init(clock: any ClockPort, logger: (any LoggerPort)? = nil) {
        self.clock = clock
        self.logger = logger
        countedSince = clock.now()
    }

    /// Gives a delivery the identity of the one shown message it announces, or remembers it for a later message.
    public func identify(_ delivery: DoorayNotification) -> DoorayNotification {
        guard delivery.recId > 0, !delivery.isTest, !delivery.hasUnverifiedTenantOrigin,
              delivery.channelId == nil || delivery.channelIdInferredFromTitle else { return delivery }
        return update { now in
            pruneEmitted(at: now)
            guard let index = announcedMessage(by: delivery) else {
                remember(delivery, at: now)
                return delivery
            }
            if emitted[index].delivery == nil {
                emitted[index].delivery = delivery
                counts.paired += 1
            }
            let message = emitted[index].message
            var identified = delivery
            identified.channelId = message.notification.channelId
            identified.channelSeq = message.notification.channelSeq
            identified.channelLogId = message.notification.channelLogId
            identified.thread = message.notification.thread
            identified.channelIdInferredFromTitle = false
            if message.isDirect { identified.hasVerifiedDirectOpponent = true }
            return identified
        }
    }

    /// Records a message that is being shown. Returns the waiting delivery that already announced it, if any.
    func pair(_ message: ServerMessage) -> DoorayNotification? {
        update { now in
            let matching = deliveries.indices.filter { matches(deliveries[$0], message) }
            // Without IDs, only a shared title shows that deliveries belong to one room.
            let index = Self.choose(
                matching, title: message.notification.title, date: message.notification.deliveredDate,
                titleOf: { deliveries[$0].title }, dateOf: { deliveries[$0].deliveredDate }, roomOf: { deliveries[$0].title }
            )
            let delivery = index.map { deliveries.remove(at: $0) }
            if delivery != nil {
                counts.paired += 1
                counts.unpaired = max(0, counts.unpaired - 1)
            }
            pruneEmitted(at: now)
            if emitted.count >= Self.maxEmitted { emitted.removeFirst() }
            emitted.append(Emitted(message: message, recordedAt: now, delivery: delivery))
            counts.emitted += 1
            return delivery
        }
    }

    func recordSuppressed(_ item: Suppressed) {
        lock.withLock {
            if suppressed.count >= Self.maxSuppressed { suppressed.removeFirst() }
            suppressed.append(item)
        }
    }

    /// A waiting delivery turned out to announce a message that was kept off the board.
    func recordExplained(_ delivery: DoorayNotification, isRuleMiss: Bool) {
        update { _ in
            deliveries.removeAll { $0.hasSameLocalDelivery(as: delivery) }
            if isRuleMiss { counts.ruleMiss += 1 }
            counts.unpaired = max(0, counts.unpaired - 1)
        }
    }

    func isWaiting(_ delivery: DoorayNotification) -> Bool {
        lock.withLock { deliveries.contains { $0.hasSameLocalDelivery(as: delivery) } }
    }

    /// Whether macOS announced something under this title that no shown message explains.
    func hasWaitingDelivery(titled title: String, deliveredBy date: Date) -> Bool {
        lock.withLock {
            deliveries.contains { $0.deliveredDate <= date && ChannelTitleMatcher.titlesMatch($0.title, title) }
        }
    }

    /// Suppressed messages sent close enough to be the one this delivery announces.
    func suppressed(near delivery: DoorayNotification) -> [Suppressed] {
        lock.withLock {
            suppressed.filter {
                $0.tenantHost == delivery.tenantHost && $0.accountGeneration == delivery.roomReadAccountGeneration
                    && abs($0.at.timeIntervalSince(delivery.deliveredDate)) <= Self.matchWindow
            }
        }
    }

    /// Compares the text, sender and time. The title is left out: a renamed or untitled room can differ in it.
    func matches(_ delivery: DoorayNotification, _ message: ServerMessage) -> Bool {
        // Cheap enough to run first: most candidates are minutes apart.
        guard abs(delivery.deliveredDate.timeIntervalSince(message.notification.deliveredDate)) <= Self.matchWindow else { return false }
        // Only direct and service rooms announce a message without its sender.
        if delivery.sender == nil, !message.isDirect,
           !ChannelTitleMatcher.titlesMatch(delivery.title, message.notification.title) { return false }
        let delivery = message.isDirect && delivery.sender != nil ? Self.withoutSender(delivery) : delivery
        var candidate = message.notification.retitled(delivery.title)
        if delivery.matchesDelivery(of: candidate, within: Self.matchWindow) { return true }
        return message.alternateBodies.contains { body in
            candidate.cleanBody = MessageParser.cleanBodyPreservingPrefix(body)
            return delivery.matchesDelivery(of: candidate, within: Self.matchWindow)
        }
    }

    func removeAll() {
        lock.withLock {
            emitted.removeAll()
            suppressed.removeAll()
            deliveries.removeAll()
        }
    }

    // Called under `lock`.
    private func pruneEmitted(at now: Date) {
        emitted.removeAll { now.timeIntervalSince($0.recordedAt) > Self.messageRetention }
    }

    // Called under `lock`.
    private func announcedMessage(by delivery: DoorayNotification) -> Int? {
        if let known = emitted.firstIndex(where: { $0.delivery?.hasSameLocalDelivery(as: delivery) == true }) { return known }
        let matching = emitted.indices.filter { emitted[$0].delivery == nil && matches(delivery, emitted[$0].message) }
        return Self.choose(
            matching, title: delivery.title, date: delivery.deliveredDate,
            titleOf: { emitted[$0].message.notification.title }, dateOf: { emitted[$0].message.notification.deliveredDate },
            roomOf: { emitted[$0].message.notification.channelId }
        )
    }

    // Called under `lock`.
    private func remember(_ delivery: DoorayNotification, at now: Date) {
        deliveries.removeAll { now.timeIntervalSince($0.deliveredDate) > Self.deliveryRetention }
        guard !deliveries.contains(where: { $0.hasSameLocalDelivery(as: delivery) }) else { return }
        if deliveries.count >= Self.maxDeliveries { deliveries.removeFirst() }
        var sample = delivery
        sample.attachment = nil
        sample.channelId = nil
        sample.channelIdInferredFromTitle = false
        deliveries.append(sample)
        counts.unpaired += 1
    }

    /// Direct messages have no sender prefix, so text before a colon is part of the message.
    private static func withoutSender(_ delivery: DoorayNotification) -> DoorayNotification {
        var direct = NotificationClassifier.makeNotification(
            id: delivery.id, recId: delivery.recId, title: delivery.title, subtitle: delivery.subtitle, body: delivery.body,
            deliveredDate: delivery.deliveredDate, isTest: false, rule: MentionRule(), inferSenderFromBody: false
        )
        direct.tenantHost = delivery.tenantHost
        direct.roomReadAccountGeneration = delivery.roomReadAccountGeneration
        direct.tenantDiscriminator = delivery.tenantDiscriminator
        return direct
    }

    /// The title settles candidates from several rooms; within one room, the closest in time wins.
    private static func choose(
        _ candidates: [Int], title: String, date: Date, titleOf: (Int) -> String, dateOf: (Int) -> Date, roomOf: (Int) -> String?
    ) -> Int? {
        guard candidates.count > 1 else { return candidates.first }
        let named = candidates.filter { ChannelTitleMatcher.titlesMatch(title, titleOf($0)) }
        let pool = named.isEmpty ? candidates : named
        guard Set(pool.map(roomOf)).count == 1 else { return nil }
        return pool.min { abs(dateOf($0).timeIntervalSince(date)) < abs(dateOf($1).timeIntervalSince(date)) }
    }

    // Also writes the summary, so that no timer has to run while nothing arrives.
    private func update<Result>(_ body: (Date) -> Result) -> Result {
        let now = clock.now()
        let (result, summary) = lock.withLock { () -> (Result, Counts?) in
            var summary: Counts?
            if now.timeIntervalSince(countedSince) >= Self.summaryInterval {
                if !counts.isEmpty { summary = counts }
                counts = Counts()
                countedSince = now
            }
            return (body(now), summary)
        }
        if let summary {
            logger?.log("read-sync", "pairing", fields: [
                "emitted": .number(summary.emitted), "paired": .number(summary.paired),
                "ruleMiss": .number(summary.ruleMiss), "unpaired": .number(summary.unpaired),
            ])
        }
        return result
    }
}
