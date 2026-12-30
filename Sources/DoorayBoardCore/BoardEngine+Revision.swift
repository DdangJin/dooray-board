import Foundation

extension BoardEngine {
    struct MessageKey: Hashable {
        let conversation: ThreadAccountChannelKey
        let seq: Int64
    }

    /// Marks an edited or deleted message wherever it is kept. The message itself stays as delivered:
    /// its card, order, priority and read position do not change, and nothing is announced again.
    @discardableResult
    public func applyMessageChange(
        _ change: MessageChange, tenantHost: String?, accountGeneration: UInt64?
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let key = MessageKey(
            conversation: ThreadAccountChannelKey(
                tenantHost: tenantHost, channelId: change.channelId, accountGeneration: accountGeneration
            ),
            seq: change.seq
        )
        let previous = messageRevisions[key]
        var revision = previous ?? MessageRevision()
        switch change.kind {
        case .edited(let text): revision.editedText = text
        case .deleted: revision.isDeleted = true
        }
        guard revision != previous else { return [] }
        // The change can arrive before its message, which waits for the read position of its room.
        messageRevisions[key] = revision
        messageRevisionOrder.removeAll { $0 == key }
        messageRevisionOrder.append(key)
        if messageRevisionOrder.count > maxMessageRevisions {
            messageRevisions.removeValue(forKey: messageRevisionOrder.removeFirst())
        }
        return markRevisedMessagesLocked(key)
    }

    /// The verified messages of one account that are on display or waiting to be, by room or thread.
    public func retainedMessageSequences(tenantHost: String?, accountGeneration: UInt64) -> [String: Set<Int64>] {
        lock.lock()
        defer { lock.unlock() }

        var sequences: [String: Set<Int64>] = [:]
        func collect(_ messages: [DoorayNotification]) {
            for message in messages where message.revision?.isDeleted != true {
                guard !message.isTest, let channelId = message.conversationChannelId else { continue }
                message.forEachReceipt { receipt in
                    guard let seq = receipt.channelSeq, receipt.tenantHost == tenantHost,
                          receipt.roomReadAccountGeneration == accountGeneration else { return }
                    sequences[channelId, default: []].insert(seq)
                }
            }
        }
        for card in _snapshot.cards { collect(card.retainedMessages) }
        for snoozed in _snapshot.snoozedCards { collect(snoozed.card.retainedMessages) }
        collect(bannerNotifications)
        collect(pausedArrivals)
        return sequences
    }

    func applyKnownRevisionLocked(to message: inout DoorayNotification) {
        guard !messageRevisions.isEmpty, let key = Self.messageKey(of: message),
              let revision = messageRevisions[key] else { return }
        if message.contentVisibility == .everything {
            message.revision = revision
        } else if revision.isDeleted {
            message.revision = MessageRevision(isDeleted: true)
        }
    }

    /// The end of the deleted messages that directly follow a read position. The server never reports those as read,
    /// but someone reading the room up to the position has nothing left to read there.
    func endOfDeletionsLocked(after seq: Int64, in conversation: ThreadAccountChannelKey) -> Int64 {
        var end = seq
        while end < .max, isDeletedLocked(MessageKey(conversation: conversation, seq: end + 1)) { end += 1 }
        return end
    }

    private func isDeletedLocked(_ key: MessageKey) -> Bool {
        // Changes are remembered for a limited number of messages, but a retained message keeps its own mark.
        messageRevisions[key]?.isDeleted == true || containsRetainedDeliveryLocked {
            $0.revision?.isDeleted == true && $0.channelSeq == key.seq && Self.messageKey(of: $0) == key
        }
    }

    private static func messageKey(of message: DoorayNotification) -> MessageKey? {
        guard !message.isTest, let seq = message.channelSeq,
              let channelId = message.conversationChannelId else { return nil }
        return MessageKey(
            conversation: ThreadAccountChannelKey(
                tenantHost: message.tenantHost, channelId: channelId, accountGeneration: message.roomReadAccountGeneration
            ),
            seq: seq
        )
    }

    /// The message's own receipt in a row, which repeated bot messages share.
    private static func receiptID(in message: DoorayNotification, for key: MessageKey) -> UUID? {
        guard !message.isTest, message.conversationChannelId == key.conversation.channelId else { return nil }
        var id: UUID?
        message.forEachReceipt { receipt in
            if receipt.channelSeq == key.seq, receipt.tenantHost == key.conversation.tenantHost,
               receipt.roomReadAccountGeneration == key.conversation.accountGeneration { id = receipt.id }
        }
        return id
    }

    private func markRevisedMessagesLocked(_ key: MessageKey) -> [BoardEffect] {
        var marked: DoorayNotification?
        var split: FoldedReceiptSplit?
        func mark(_ messages: inout [DoorayNotification]) -> Bool {
            for index in messages.indices {
                guard let id = Self.receiptID(in: messages[index], for: key) else { continue }
                // Only one of the repeats changed, so it needs a row of its own.
                split = isolateFoldedReceiptLocked(in: &messages, at: index, id: id)
                applyKnownRevisionLocked(to: &messages[index])
                marked = messages[index]
                return true
            }
            return false
        }
        func mark(_ card: inout ChannelCard) -> Bool {
            guard mark(&card.retainedMessages) else { return false }
            if split == nil { boundCardRetentionLocked(&card) } else { sortAndCapMessagesLocked(in: &card) }
            return true
        }

        _ = mark(&_snapshot.recentNotifications)
        _ = mark(&pausedArrivals)
        for index in _snapshot.dismissedHistory.indices { _ = mark(&_snapshot.dismissedHistory[index]) }
        for index in mutedCardRestoreBuffer.indices { _ = mark(&mutedCardRestoreBuffer[index].card) }
        for index in _snapshot.snoozedCards.indices where mark(&_snapshot.snoozedCards[index].card) {
            clearCardSummary(&_snapshot.snoozedCards[index].card)
        }

        var effects: [BoardEffect] = []
        if mark(&bannerNotifications), let marked {
            if let split {
                inheritBannerAdmissionLocked(split)
                presentSplitBannerLocked(split, to: &effects)
            } else if canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden {
                effects.append(.updateBanner(marked))
            }
        }
        var boardChanged = false
        for index in _snapshot.cards.indices {
            let before = _snapshot.cards[index]
            guard mark(&_snapshot.cards[index]) else { continue }
            invalidateChangedSummaryLocked(for: before, at: index, to: &effects)
            boardChanged = true
        }
        let settings = settingsStore.load()
        if boardChanged, settings.displayMode == .dedicatedBoard, !_snapshot.isScreenLocked, !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            effects.append(.renderBoard(_snapshot))
        }
        if let marked { logDecisionLocked("board", "revised", item: marked, reason: marked.revision?.isDeleted == true ? "deleted" : "edited") }
        return effects
    }
}
