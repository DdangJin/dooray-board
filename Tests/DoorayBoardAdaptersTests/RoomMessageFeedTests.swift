@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Ordinary room messages from the server")
struct RoomMessageFeedTests {
    private typealias Harness = RoomFeedHarness

    @Test("A message is shown with its room, sequence and sender once Messenger had time to mark it read")
    func messageIsShown() throws {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.advance(by: 0.4)
        #expect(h.shown.elements.isEmpty)
        h.advance(by: 0.1)
        let message = try #require(h.shown.elements.first)
        #expect(h.shown.elements.count == 1 && h.resolved.elements.isEmpty)
        #expect(message.recId == 0 && message.channelId == "101" && message.channelSeq == 5 && message.channelLogId == "905")
        #expect(message.title == "배포 알림" && message.sender == "홍길동" && message.cleanBody == "확인 부탁드립니다")
        #expect(message.tenantHost == Harness.host && message.roomReadAccountGeneration == 1)
        #expect(message.priority == .group && !message.hasVerifiedDirectOpponent)
        #expect(h.logger.messages.contains { $0.contains("event=detected") && $0.contains("channelId=101 seq=5 source=server") })

        // The socket may repeat an event.
        h.send(.message(channelId: "101", seq: 5))
        h.advance(by: 1)
        #expect(h.shown.elements.count == 1)
    }

    @Test("Messages of a silent room are ruled out without reading them")
    func silentRoomCostsNoRequest() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5, room: "102"))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        #expect(h.fetcher.logRequests.elements.isEmpty && h.fetcher.nameRequests.elements.isEmpty)
        #expect(h.suppressionReasons() == ["roomOff"])
    }

    @Test("A room on screen reads its message at once, and only up to the read sequence")
    func immediateReadSuppressesMessage() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.post(h.entry(6))
        h.send(.read(channelId: "101", through: 5))
        h.advance(by: 0.5)
        #expect(h.shown.elements.map(\.channelSeq) == [6])
        #expect(h.suppressionReasons() == ["read"])

        // The read can also overtake the message.
        h.send(.read(channelId: "101", through: 7))
        h.post(h.entry(7))
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.channelSeq) == [6])
    }

    @Test("Messages Messenger never announces are not shown")
    func messagesWithoutNotification() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5, sender: Harness.viewer))
        h.post(h.entry(6, type: 1))
        var reasoning = h.entry(7)
        reasoning.isReasoning = true
        h.post(reasoning)
        h.post(h.entry(8, text: ""))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        // Own and system messages can never explain a delivery.
        #expect(h.suppressionReasons() == ["reasoning", "empty"])
    }

    @Test("A room without a title is named as Messenger names it")
    func roomTitles() throws {
        let h = Harness()
        h.fetcher.names.value = ["7": "홍길동", "8": "김개발"]
        h.fetcher.directory.value = [
            h.room("201", kind: .direct, opponent: "7"),
            h.room("202", members: [Harness.viewer, "8", "7"]),
            h.room("203", members: [Harness.viewer, "7", "99"]),
            h.room("204"),
        ]
        h.send(.connected)
        for room in ["201", "202", "203", "204"] { h.post(h.entry(5, room: room)) }
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.title) == ["홍길동", "김개발, 홍길동"])
        #expect(h.suppressionReasons() == ["unknownTitle", "unknownTitle"])

        let direct = try #require(h.shown.elements.first)
        #expect(direct.priority == .dm && direct.hasVerifiedDirectOpponent && direct.sender == "홍길동")
    }

    @Test("A mention of the viewer is recognized by member ID, not by name")
    func directMention() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5, text: "@본인 확인", mentions: ["99"]))
        h.post(h.entry(6, text: "@본인 확인", mentions: [Harness.viewer]))
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.priority) == [.group, .mention])
    }

    @Test("A sender without a name leaves a group message to macOS instead of passing it off as a direct one")
    func unnamedSender() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5, sender: "99"))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        #expect(h.suppressionReasons() == ["unknownSender"])
    }

    @Test("Messages wait for the room list and for rooms it does not name yet")
    func messagesWaitForDirectory() {
        let h = Harness()
        h.fetcher.names.value = ["7": "홍길동"]
        h.fetcher.directory.value = nil
        h.send(.connected)
        h.post(h.entry(5))
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 5, read: 4)]
        h.advance(by: 30)
        #expect(h.shown.elements.isEmpty)
        // A failed list is loaded again after a minute. The unread message is still found in the log.
        h.advance(by: 31)
        #expect(h.shown.elements.map(\.channelSeq) == [5])

        h.post(h.entry(1, room: "103"))
        h.advance(by: 1)
        h.fetcher.directory.withLock { $0?.append(h.room("103", title: "새 대화방", seq: 1)) }
        h.send(.settingsChanged)
        #expect(h.shown.elements.map(\.channelId) == ["101", "103"])
    }

    enum Unavailable: CaseIterable { case hiddenContent, noSettings }

    @Test("Without permission to show content or without room settings, only macOS notifications are used",
          arguments: Unavailable.allCases)
    func serverMessagesAreWithheld(cause: Unavailable) {
        let h = Harness()
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", notification: cause == .noSettings ? .unknown : .on)]
        h.fetcher.account.value = .init(desktopNotifications: .on, showsContent: cause == .noSettings)
        h.send(.connected)
        h.post(h.entry(5))
        h.post(h.entry(6))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty && h.fetcher.logRequests.elements.isEmpty)
        let event = cause == .noSettings ? "level=warning event=settingsUnavailable" : "level=info event=serverFirstDisabled"
        #expect(h.logger.messages.filter { $0.contains(event) }.count == 1)
    }

    @Test("A log that lags behind the socket is read once more", arguments: [true, false])
    func laggingLog(recovers: Bool) {
        let h = Harness()
        h.connect()
        h.send(.message(channelId: "101", seq: 5))
        if recovers { h.record(h.entry(5)) }
        h.advance(by: 1)
        #expect(h.fetcher.logRequests.elements == ["101", "101"])
        #expect(h.shown.elements.map(\.channelSeq) == (recovers ? [5] : []))
        #expect(h.logger.messages.contains { $0.contains("event=messageUnavailable") } == !recovers)
        h.advance(by: 60)
        #expect(h.fetcher.logRequests.elements.count == 2)
    }

    @Test("A notification that arrived first is identified instead of shown again")
    func earlierDeliveryIsIdentified() throws {
        let h = Harness()
        h.connect()
        let waiting = h.delivery(47, "이전 방 이름", "홍길동: 확인 부탁드립니다")
        h.sync.resolve(waiting)
        h.post(h.entry(5))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        let result = try #require(h.resolved.elements.first)
        #expect(result.delivery == waiting.id && result.message.channelSeq == 5 && result.message.channelId == "101")
    }

    // MARK: Catch-up

    @Test("Reconnecting shows the unread messages of the gap once, and only from rooms that notify")
    func reconnectCatchesUp() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.advance(by: 1)
        h.advance(by: 60)
        let old = h.entry(6, at: h.clock.now().addingTimeInterval(-30))
        h.send(.disconnected)
        h.advance(by: 600)
        for entry in [old, h.entry(7), h.entry(8, sender: Harness.viewer), h.entry(9), h.entry(1, room: "102"), h.entry(3, room: "103"), h.entry(4, room: "104")] {
            h.record(entry)
        }
        h.fetcher.directory.value = [
            h.room("101", title: "배포 알림", seq: 9, read: 7), h.room("102", title: "잡담", notification: .off, seq: 1),
            h.room("103", title: "읽은 방", seq: 3, read: 3), h.room("104", title: "조용한 방", seq: 4, updatedAt: h.clock.now().addingTimeInterval(-900)),
        ]
        let requests = h.fetcher.logRequests.elements.count
        h.send(.connected)
        #expect(h.shown.elements.map(\.channelSeq) == [5, 9])
        #expect(h.fetcher.logRequests.elements.dropFirst(requests).filter { $0 != "101" }.isEmpty)

        // Nothing is left for the next connection to repeat.
        h.send(.disconnected)
        h.send(.connected)
        #expect(h.shown.elements.map(\.channelSeq) == [5, 9])
    }

    @Test("A message interrupted by a disconnect is found again")
    func interruptedMessageIsCaughtUp() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.send(.disconnected)
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 5, read: 4)]
        h.send(.connected)
        #expect(h.shown.elements.map(\.channelSeq) == [5])
    }

    @Test("A live message waits for its room's catch-up and is shown once, in order")
    func liveMessageDuringCatchUp() {
        let h = Harness()
        h.connect()
        h.send(.disconnected)
        h.advance(by: 10)
        h.record(h.entry(6))
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 6, read: 5)]
        h.fetcher.holdsLogs.value = true
        h.send(.connected)
        h.fetcher.holdsLogs.value = false
        h.post(h.entry(7))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        h.releaseLogs()
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.channelSeq) == [6, 7])
    }

    enum Discarded: CaseIterable { case longGap, otherAccount }

    @Test("A gap of more than four hours or another account's history is not replayed", arguments: Discarded.allCases)
    func gapIsDiscarded(cause: Discarded) {
        let h = Harness()
        h.connect()
        h.send(.disconnected)
        h.advance(by: cause == .longGap ? 4 * 3_600 + 1 : 60)
        if cause == .otherAccount { h.accountGeneration.value = 2 }
        h.record(h.entry(6))
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 6, read: 5)]
        h.send(.connected)
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        h.post(h.entry(7))
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.channelSeq) == [7])
        #expect(h.shown.elements.first?.roomReadAccountGeneration == h.accountGeneration.value)
    }
}

@Suite("Pairing macOS notifications with server messages")
struct DeliveryPairingTests {
    private func message(
        _ h: RoomFeedHarness, _ seq: Int64, room: String = "101", title: String = "배포 알림", text: String = "확인했습니다",
        isDirect: Bool = false, translations: [String] = [], after delay: TimeInterval = 0
    ) -> DeliveryPairing.ServerMessage {
        let entry = h.entry(seq, room: room, text: text, at: h.clock.now().addingTimeInterval(delay))
        return .init(notification: ServerMessageFactory.notification(
            for: entry, title: title, thread: nil, isDirect: isDirect, viewerId: RoomFeedHarness.viewer, sender: "홍길동",
            mentionRule: MentionRule(), scope: .init(tenantHost: RoomFeedHarness.host, accountGeneration: 1, tenantDiscriminator: nil)
        ), alternateBodies: translations, isDirect: isDirect)
    }

    @Test func textSenderAndTimeDecideWhileTheTitleDoesNot() {
        let h = RoomFeedHarness()
        let server = message(h, 5)
        #expect(h.pairing.matches(h.delivery(1, "이전 이름", "홍길동: 확인했습니다"), server))
        #expect(!h.pairing.matches(h.delivery(1, "배포 알림", "김개발: 확인했습니다"), server))
        #expect(!h.pairing.matches(h.delivery(1, "배포 알림", "홍길동: 확인"), server))
        #expect(!h.pairing.matches(h.delivery(1, "배포 알림", "홍길동: 확인했습니다", at: h.clock.now().addingTimeInterval(6)), server))
        var foreign = h.delivery(1, "배포 알림", "홍길동: 확인했습니다")
        foreign.roomReadAccountGeneration = 2
        #expect(!h.pairing.matches(foreign, server))
    }

    @Test("A notification without a sender belongs to a group message only under that group's title")
    func senderlessDelivery() {
        let h = RoomFeedHarness()
        let direct = h.delivery(1, "홍길동", "확인했습니다")
        #expect(h.pairing.matches(direct, message(h, 5, title: "홍길동", isDirect: true)))
        #expect(!h.pairing.matches(direct, message(h, 5)))
        #expect(h.pairing.matches(h.delivery(1, "Dooray! News", "확인했습니다"), message(h, 5, title: "Dooray! News")))
    }

    @Test func aColonInADirectMessageIsText() {
        let h = RoomFeedHarness()
        let server = message(h, 5, title: "홍길동", text: "참석자: 확인했습니다", isDirect: true)
        #expect(h.pairing.matches(h.delivery(1, "홍길동", "참석자: 확인했습니다"), server))
    }

    @Test func anAppMessageMatchesInEveryLanguage() {
        let h = RoomFeedHarness()
        let server = message(h, 5, text: "Approved", translations: ["승인됨"])
        #expect(h.pairing.matches(h.delivery(1, "배포 알림", "홍길동: 승인됨"), server))
    }

    @Test("The same words waiting for two rooms are told apart by title, and otherwise left alone")
    func ambiguousDeliveries() {
        let h = RoomFeedHarness()
        let first = h.delivery(1, "배포 알림", "홍길동: 확인했습니다")
        let second = h.delivery(2, "잡담", "홍길동: 확인했습니다")
        h.pairing.recordUnpaired(first)
        h.pairing.recordUnpaired(second)
        #expect(h.pairing.claimDelivery(for: message(h, 9, room: "103", title: "이름 바뀐 방")) == nil)
        #expect(h.pairing.claimDelivery(for: message(h, 5))?.id == first.id)
        #expect(h.pairing.claimDelivery(for: message(h, 7, room: "102", title: "잡담"))?.id == second.id)
        #expect(h.pairing.claimDelivery(for: message(h, 5)) == nil)
    }

    @Test func repeatedWordsInOneRoomPairInOrder() {
        let h = RoomFeedHarness()
        let first = h.delivery(1, "배포 알림", "홍길동: 확인했습니다", at: h.clock.now().addingTimeInterval(0.3))
        let second = h.delivery(2, "배포 알림", "홍길동: 확인했습니다", at: h.clock.now().addingTimeInterval(3.3))
        h.pairing.recordUnpaired(first)
        h.pairing.recordUnpaired(second)
        #expect(h.pairing.claimDelivery(for: message(h, 6, after: 3))?.id == second.id)
        #expect(h.pairing.claimDelivery(for: message(h, 5))?.id == first.id)
    }

    @Test func countsAreSummarizedOnlyAfterActivity() {
        let h = RoomFeedHarness()
        func summaries() -> [String] { h.logger.messages.filter { $0.contains("event=pairing") } }
        h.clock.advance(by: 601)
        h.pairing.recordUnpaired(h.delivery(1, "배포 알림", "홍길동: 확인했습니다"))
        #expect(summaries().isEmpty)
        let server = message(h, 5)
        let delivery = h.pairing.claimDelivery(for: server)
        h.pairing.recordEmitted(server, pairedWith: delivery)
        h.clock.advance(by: 601)
        h.pairing.recordUnpaired(h.delivery(2, "잡담", "홍길동: 네"))
        #expect(summaries() == ["[read-sync] level=info event=pairing emitted=1 paired=1 ruleMiss=0 unpaired=0"])
    }
}
