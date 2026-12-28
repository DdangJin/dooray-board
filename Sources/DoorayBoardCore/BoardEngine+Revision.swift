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
        // The system delivers a notification seconds after its message, so the change can arrive first.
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
                guard let key = Self.messageKey(of: message), key.conversation.tenantHost == tenantHost,
                      key.conversation.accountGeneration == accountGeneration else { continue }
                sequences[key.conversation.channelId, default: []].insert(key.seq)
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
        message.revision = revision
    }

    private static func messageKey(of message: DoorayNotification) -> MessageKey? {
        guard !message.isTest, !message.channelIdInferredFromTitle, let seq = message.channelSeq,
              let channelId = message.conversationChannelId else { return nil }
        return MessageKey(
            conversation: ThreadAccountChannelKey(
                tenantHost: message.tenantHost, channelId: channelId, accountGeneration: message.roomReadAccountGeneration
            ),
            seq: seq
        )
    }

    private func markRevisedMessagesLocked(_ key: MessageKey) -> [BoardEffect] {
        var marked: DoorayNotification?
        func mark(_ messages: inout [DoorayNotification]) -> Bool {
            guard let index = messages.firstIndex(where: { Self.messageKey(of: $0) == key }) else { return false }
            applyKnownRevisionLocked(to: &messages[index])
            marked = messages[index]
            return true
        }
        func mark(_ card: inout ChannelCard) -> Bool {
            guard mark(&card.retainedMessages) else { return false }
            boundCardRetentionLocked(&card)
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
        if mark(&bannerNotifications), let marked, canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden {
            effects.append(.updateBanner(marked))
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
