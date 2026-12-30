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
        #expect(h.shown.elements.count == 1)
        #expect(message.channelId == "101" && message.channelSeq == 5)
        #expect(message.title == "배포 알림" && message.sender == "홍길동" && message.cleanBody == "확인 부탁드립니다")
        #expect(message.tenantHost == Harness.host && message.roomReadAccountGeneration == 1)
        #expect(message.roomRuleKey == RoomRuleTarget.accountKey("101", accountDiscriminator: Harness.account(for: 1)))
        #expect(message.priority == .group && message.messageKind == .group)
        #expect(h.logger.messages.contains { $0.contains("event=detected") && $0.contains("channelId=101 seq=5 source=server") })

        // The socket may repeat an event.
        h.send(.message(channelId: "101", seq: 5))
        h.advance(by: 1)
        #expect(h.shown.elements.count == 1)
    }

    @Test("The author of a forwarded message is looked up like a sender, and only the message is searched for mentions")
    func forwardedAuthorIsNamed() throws {
        let h = Harness()
        h.mentionRule.value = MentionRule(keywords: ["김개발", "예시방"])
        h.connect()
        for (seq, author, text) in [(5, "8", "전달한 글"), (6, "99", "전달한 글"), (7, "8", "김개발 님 확인")] as [(Int64, String, String)] {
            var entry = h.entry(seq, text: text)
            entry.forward = .init(roomTitle: "예시방", authorName: nil, authorId: author)
            h.post(entry)
        }
        h.advance(by: 10)
        let shown = h.shown.elements.sorted { ($0.channelSeq ?? 0) < ($1.channelSeq ?? 0) }
        try #require(shown.count == 3)
        #expect(shown.map(\.sender) == ["홍길동", "홍길동", "홍길동"])
        // An unknown author must not hold the message back.
        #expect(shown.map(\.forwardedFrom) == ["예시방 · 김개발 작성", "예시방", "예시방 · 김개발 작성"])
        #expect(shown.map(\.priority) == [.group, .group, .mention])
    }

    @Test("Room title and message text do not classify a person as a bot or media")
    func literalRoomMessage() throws {
        let h = Harness()
        h.fetcher.names.value = ["7": "Reporter"]
        h.fetcher.directory.value = [h.room("101", title: "Dooray! News")]
        h.send(.connected)
        h.post(h.entry(5, text: "[스티커]"))
        h.advance(by: 1)

        let message = try #require(h.shown.elements.first)
        #expect(message.priority == .group)
        #expect(message.mediaKind == nil)
        #expect(message.sender == "Reporter" && message.cleanBody == "[스티커]")
    }

    @Test("Server row and room types decide the base kind even when the sender has a human name")
    func serverKinds() throws {
        let h = Harness()
        h.fetcher.names.value = ["7": "Member", "77": "Automation App"]
        h.fetcher.directory.value = [
            h.room("101", kind: .direct), h.room("102", kind: .bot),
            h.room("103", kind: .directBot), h.room("104", kind: .directNotice),
        ]
        h.send(.connected)
        h.post(h.entry(5, type: 6, sender: "77", mentions: [Harness.viewer]))
        h.post(h.entry(6, type: 2, sender: "77"))
        h.post(h.entry(7))
        for channelID in ["102", "103", "104"] { h.post(h.entry(5, room: channelID)) }
        h.advance(by: 1)

        let mentioned = try #require(h.shown.elements.first { $0.channelId == "101" && $0.channelSeq == 5 })
        #expect(mentioned.messageKind == .bot && mentioned.priority == .mention && mentioned.sender == "Automation App")
        let typedBot = try #require(h.shown.elements.first { $0.channelId == "101" && $0.channelSeq == 6 })
        #expect(typedBot.messageKind == .bot && typedBot.priority == .bot)
        let direct = try #require(h.shown.elements.first { $0.channelId == "101" && $0.channelSeq == 7 })
        #expect(direct.messageKind == .dm && direct.priority == .dm)
        for channelID in ["102", "103", "104"] {
            let automated = try #require(h.shown.elements.first { $0.channelId == channelID })
            #expect(automated.priority == .bot && automated.messageKind == .bot)
        }
    }

    @Test("Unclassified messages settle without showing or blocking later messages")
    func unsupportedKinds() {
        let h = Harness()
        h.fetcher.names.value = ["7": "Member"]
        h.fetcher.directory.value = [h.room("101"), h.room("102", kind: .other)]
        h.send(.connected)
        h.post(h.entry(5, room: "102", mentions: [Harness.viewer]))
        h.post(h.entry(5, type: 97, mentions: [Harness.viewer]))
        h.post(h.entry(6, type: -1))
        h.post(h.entry(7))
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.channelSeq) == [7])
        #expect(h.logger.messages.contains { $0.contains("event=unsupportedRoomKind count=1") })
        #expect(!h.fetcher.logRequests.elements.contains("102"))
    }

    @Test("Messages of a silent room are ruled out without reading them")
    func silentRoomCostsNoRequest() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5, room: "102"))
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        #expect(!h.fetcher.logRequests.elements.contains("102"))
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
    }

    @Test("A room without a title is named as Messenger names it, as far as its members' names are known")
    func roomTitles() throws {
        let h = Harness()
        h.fetcher.names.value = ["7": "홍길동", "8": "김개발"]
        h.fetcher.directory.value = [
            h.room("201", kind: .direct, opponent: "7"),
            h.room("202", members: [Harness.viewer, "8", "7"]),
            h.room("203", members: [Harness.viewer, "7", "99", "98"]),
            h.room("204"),
        ]
        h.send(.connected)
        for room in ["201", "202", "203", "204"] { h.post(h.entry(5, room: room)) }
        h.advance(by: 1)
        let titles = Dictionary(uniqueKeysWithValues: h.shown.elements.map { ($0.channelId, $0.title) })
        #expect(titles == ["201": "홍길동", "202": "김개발, 홍길동", "203": "홍길동 외 2명", "204": "이름 없는 대화방"])

        let direct = try #require(h.shown.elements.first { $0.channelId == "201" })
        #expect(direct.priority == .dm && direct.messageKind == .dm && direct.sender == "홍길동")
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

    @Test("A message is shown without its sender's name if a second lookup does not find it either", arguments: [true, false])
    func unnamedSender(isFoundLater: Bool) throws {
        let h = Harness()
        h.connect()
        h.post(h.entry(5, sender: "99"))
        if isFoundLater { h.fetcher.names.withLock { $0["99"] = "이영희" } }
        h.advance(by: 0.9)
        #expect(h.shown.elements.isEmpty)
        h.advance(by: 0.1)
        let message = try #require(h.shown.elements.first)
        // Name resolution doesn't determine the room's kind.
        #expect(message.sender == (isFoundLater ? "이영희" : nil) && message.priority == .group)
        #expect(h.fetcher.nameRequests.elements.count == 2)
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
        h.fetcher.directory.withLock { $0?.append(h.room("103", title: "새 대화방", seq: 1, read: 0)) }
        h.send(.settingsChanged)
        #expect(h.shown.elements.map(\.channelId) == ["101", "103"])
    }

    @Test("Text the user hides from notifications does not reach the board", arguments: [MessengerNotificationRule.ContentVisibility.senderOnly, .nothing])
    func hiddenContent(visibility: MessengerNotificationRule.ContentVisibility) throws {
        let h = Harness()
        h.fetcher.account.value = .init(desktopNotifications: .on, contentVisibility: visibility)
        h.connect()
        h.post(h.entry(5, text: "비밀 @본인", mentions: [Harness.viewer]))
        h.advance(by: 1)
        let message = try #require(h.shown.elements.first)
        #expect(message.channelId == "101" && message.channelSeq == 5 && message.priority == .mention)
        #expect(message.body == "새 메시지가 도착했습니다." && message.cleanBody == message.body && message.attachment == nil)
        #expect(message.title == (visibility == .nothing ? "Dooray! Messenger" : "배포 알림"))
        #expect(message.sender == (visibility == .nothing ? nil : "홍길동"))
    }

    @Test(arguments: [false, true])
    func queuedRoomCallbackHonorsLatestSettings(disabled: Bool) {
        let queue = DispatchQueue(label: "room.delivery.test")
        let h = Harness(callbackQueue: queue)
        h.connect()
        queue.suspend()
        h.post(h.entry(5, text: "Private"))
        h.advance(by: 1)
        h.fetcher.account.value = .init(desktopNotifications: disabled ? .off : .on, contentVisibility: .nothing)
        h.send(.settingsChanged)
        queue.resume()
        queue.sync {}
        #expect(h.shown.elements.count == (disabled ? 0 : 1))
        #expect(h.shown.elements.first?.cleanBody == (disabled ? nil : "새 메시지가 도착했습니다."))
    }

    enum ChangedSetting: CaseIterable {
        case roomOff, accountOff, senderOnly, nothing
    }

    @Test("Pending messages obey restrictive settings without restoring hidden details",
          arguments: ChangedSetting.allCases, [false, true])
    func settingsChangeWhilePending(setting: ChangedSetting, waitingForNames: Bool) throws {
        let h = Harness()
        h.connect()
        h.fetcher.holdsNames.value = waitingForNames
        let attachment = NotificationAttachment(title: "Private attachment", text: "Private details", titleLink: nil, colorHex: nil)
        h.post(h.entry(5, text: "Original read text", mentions: [Harness.viewer], attachment: attachment))
        h.post(h.entry(6, text: "Original unread text", mentions: [Harness.viewer], attachment: attachment))
        h.send(.read(channelId: "101", through: 5))

        switch setting {
        case .roomOff: h.fetcher.directory.value = [h.room("101", title: "배포 알림", notification: .off)]
        case .accountOff: h.fetcher.account.value = .init(desktopNotifications: .off)
        case .senderOnly: h.fetcher.account.value = .init(desktopNotifications: .on, contentVisibility: .senderOnly)
        case .nothing: h.fetcher.account.value = .init(desktopNotifications: .on, contentVisibility: .nothing)
        }
        h.send(.settingsChanged)
        if setting == .senderOnly || setting == .nothing {
            h.fetcher.account.value = .init(desktopNotifications: .on)
            h.send(.settingsChanged)
        }
        h.releaseNames()
        h.advance(by: 1)

        if setting == .roomOff || setting == .accountOff {
            #expect(h.shown.elements.isEmpty)
            #expect(h.sync.recentNotifications.isEmpty)
        } else {
            #expect(h.shownSequences == [6])
            let message = try #require(h.shown.elements.first)
            #expect(message.body == "새 메시지가 도착했습니다." && message.cleanBody == message.body)
            #expect(message.attachment == nil && message.hasDirectMemberMention && message.priority == .mention)
            #expect(message.sender == (setting == .nothing ? nil : "홍길동"))
            #expect(message.title == (setting == .nothing ? "Dooray! Messenger" : "배포 알림"))
            #expect(h.sync.recentNotifications.first?.cleanBody == message.cleanBody)
        }
    }

    @Test("The confirmed member suppresses own messages and recognizes direct mentions if a room omits memberId")
    func roomWithoutViewerID() {
        let h = Harness()
        h.fetcher.names.value = ["7": "홍길동", Harness.viewer: "본인"]
        h.fetcher.directory.value = [
            h.room("101", members: [Harness.viewer, "7"], viewer: nil),
            h.room("102", notification: .unknown, viewer: nil),
        ]
        h.send(.connected)
        h.post(h.entry(5, sender: Harness.viewer))
        h.post(h.entry(6, mentions: [Harness.viewer]))
        h.post(h.entry(5, room: "102", mentions: [Harness.viewer]))
        h.advance(by: 1)

        #expect(h.shown.elements.map(\.channelId) == ["101", "102"])
        #expect(h.shownSequences == [6, 5])
        #expect(h.shown.elements.allSatisfy { $0.hasDirectMemberMention && $0.priority == .mention })
        #expect(h.shown.elements.first?.title == "홍길동")
    }

    @Test("An unconfirmed viewer cannot identify the author's message as someone else's")
    func roomWithoutAnyViewerID() {
        let h = Harness()
        h.fetcher.hasConfirmedViewer.value = false
        h.fetcher.directory.value = [h.room("101", title: "대화", viewer: nil)]
        h.send(.connected)
        h.post(h.entry(5, sender: Harness.viewer))
        h.advance(by: 1)

        #expect(h.shown.elements.isEmpty)
        #expect(h.sync.recentNotifications.isEmpty)
    }

    @Test("A hidden bot can match a configured keyword only in the actual content",
          arguments: [MessengerNotificationRule.ContentVisibility.senderOnly, .nothing], [false, true])
    func keywordMentionWhenHidden(visibility: MessengerNotificationRule.ContentVisibility, changesWhileHeld: Bool) {
        let h = Harness()
        let rule = MentionRule(keywords: ["important", "새 메시지가 도착했습니다."], includeChannelMention: false)
        let privateAccount = MessengerNotificationRule.Account(desktopNotifications: .on, contentVisibility: visibility)
        if !changesWhileHeld {
            h.mentionRule.value = rule
            h.fetcher.account.value = privateAccount
        }
        h.connect()
        h.post(h.entry(5, type: 6, text: "important"))
        h.post(h.entry(6, type: 6, text: "ordinary"))
        if changesWhileHeld {
            h.mentionRule.value = rule
            h.fetcher.account.value = privateAccount
            h.send(.settingsChanged)
        }
        h.advance(by: 1)

        #expect(h.shownSequences == [5, 6])
        #expect(h.shown.elements.map(\.priority) == [.mention, .bot])
        #expect(h.shown.elements.allSatisfy { $0.messageKind == .bot && $0.cleanBody == "새 메시지가 도착했습니다." })
    }

    @Test("Without the rooms' settings, only direct messages and mentions of the viewer are shown")
    func unknownSettings() {
        let h = Harness()
        h.fetcher.names.value = ["7": "홍길동"]
        h.fetcher.directory.value = [
            h.room("101", title: "배포 알림", notification: .unknown), h.room("201", kind: .direct, opponent: "7", notification: .unknown),
        ]
        h.send(.connected)
        #expect(h.monitor.currentStatus == .limited)
        h.post(h.entry(5))
        h.post(h.entry(6, mentions: [Harness.viewer]))
        h.post(h.entry(5, room: "201"))
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.channelId) == ["101", "201"] && h.shownSequences == [6, 5])
    }

    @Test("A log that lags behind the socket is read again, and left to the next room list in the end", arguments: [1.0, 6.0, 66.0])
    func laggingLog(recoversAfter delay: TimeInterval) {
        let h = Harness()
        h.connect()
        h.send(.message(channelId: "101", seq: 5))
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 5, read: 4)]
        h.advance(by: delay - 0.5)
        #expect(h.shown.elements.isEmpty)
        h.record(h.entry(5))
        h.advance(by: 1)
        #expect(h.shownSequences == [5])
        #expect(h.logger.messages.contains { $0.contains("event=messageUnavailable") } == (delay > 6))
    }

    @Test("A sequence the socket skipped is read from the log, in order and only once")
    func skippedSequence() {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.advance(by: 1)
        h.record(h.entry(6))
        h.record(h.entry(7, sender: Harness.viewer))
        h.post(h.entry(8))
        h.advance(by: 1)
        #expect(h.shownSequences == [5, 6, 8])
        h.post(h.entry(9))
        h.advance(by: 1)
        #expect(h.shownSequences == [5, 6, 8, 9])

        // A deleted message leaves a hole that no log can fill.
        let requests = h.fetcher.logRequests.elements.count
        h.post(h.entry(11))
        h.advance(by: 120)
        #expect(h.shownSequences == [5, 6, 8, 9, 11])
        #expect(h.fetcher.logRequests.elements.count == requests + 1)
    }

    // MARK: Catch-up

    @Test("Reconnecting shows every unread message of the gap once, however long it was, and only from rooms that notify",
          arguments: [600.0, 259_200.0])
    func reconnectCatchesUp(gap: TimeInterval) {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.advance(by: 1)
        h.send(.disconnected)
        h.advance(by: gap)
        for entry in [h.entry(6), h.entry(7), h.entry(8, sender: Harness.viewer), h.entry(9), h.entry(5, room: "102"), h.entry(3, room: "103")] {
            h.record(entry)
        }
        h.fetcher.directory.value = [
            h.room("101", title: "배포 알림", seq: 9, read: 6), h.room("102", title: "잡담", notification: .off, seq: 5),
            h.room("103", title: "읽은 방", seq: 3, read: 3),
        ]
        let requests = h.fetcher.logRequests.elements.count
        h.send(.connected)
        h.advance(by: 1)
        #expect(h.shownSequences == [5, 7, 9])
        #expect(Array(h.fetcher.logRequests.elements.dropFirst(requests)) == ["101"])

        // Nothing is left for the next connection to repeat.
        h.send(.disconnected)
        h.send(.connected)
        h.advance(by: 1)
        #expect(h.shownSequences == [5, 7, 9])
    }

    @Test("A room first listed after a gap counts only what arrived since the last list")
    func newRoomAfterGap() {
        let h = Harness()
        h.connect()
        h.record(h.entry(1, room: "105", at: h.clock.now().addingTimeInterval(-3_600)))
        h.send(.disconnected)
        h.advance(by: 60)
        h.record(h.entry(2, room: "105"))
        h.fetcher.directory.withLock { $0?.append(h.room("105", title: "새 대화방", seq: 2, read: 0)) }
        h.send(.connected)
        h.advance(by: 1)
        #expect(h.shownSequences == [2])
    }

    @Test("A long backlog asks for as many messages as are unread, and a failed page is tried again", arguments: [false, true])
    func longBacklog(fails: Bool) {
        let h = Harness()
        h.connect()
        h.post(h.entry(5))
        h.advance(by: 1)
        h.send(.disconnected)
        h.advance(by: 60)
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 405, read: 5)]
        let page = DoorayChannelLogsPage(entries: (6...405).map { h.entry($0) }, hasPrev: true)
        h.fetcher.pages.value = fails ? [:] : ["101": page]
        h.send(.connected)
        #expect(h.fetcher.logLimits.elements.last == 400)
        if fails {
            // The retry fails as well, so the next room list has to start over.
            h.advance(by: 10)
            #expect(h.logger.messages.contains { $0.contains("event=catchUpFailed") })
            h.fetcher.pages.value = ["101": page]
            h.advance(by: 60)
        }
        h.advance(by: 1)
        #expect(h.shown.elements.count == 401 && Set(h.shownSequences).count == 401)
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
        h.advance(by: 1)
        #expect(h.shownSequences == [5])
    }

    @Test("A live message during its room's catch-up is shown once")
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
        #expect(h.shownSequences.count == 2 && Set(h.shownSequences) == [6, 7])
    }

    @Test("Another account's history is not replayed")
    func otherAccountStartsFresh() {
        let h = Harness()
        h.connect()
        h.send(.disconnected)
        h.advance(by: 60)
        h.accountGeneration.value = 2
        h.record(h.entry(6))
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 6, read: 5)]
        h.send(.connected)
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty)
        h.post(h.entry(7))
        h.advance(by: 1)
        #expect(h.shown.elements.map(\.channelSeq) == [7])
        #expect(h.shown.elements.first?.roomReadAccountGeneration == h.accountGeneration.value)
        let current = RoomRuleTarget.accountKey("101", accountDiscriminator: Harness.account(for: 2))
        let previous = RoomRuleTarget.accountKey("101", accountDiscriminator: Harness.account(for: 1))
        #expect(h.shown.elements.first?.roomRuleKey == current)
        #expect(h.shown.elements.first?.matchesRoomRule(previous) == false)
    }

    // MARK: Recall

    @Test("Recall offers what arrived before the app started without announcing it, then what was shown")
    func recentMessages() {
        let h = Harness()
        h.fetcher.names.value = ["7": "홍길동"]
        let hourAgo = h.clock.now().addingTimeInterval(-3_600)
        for entry in [h.entry(3, at: hourAgo), h.entry(4, sender: Harness.viewer, at: hourAgo), h.entry(1, room: "102", at: hourAgo)] { h.record(entry) }
        h.fetcher.directory.value = [
            h.room("101", title: "배포 알림", seq: 4, read: 4, updatedAt: hourAgo), h.room("102", title: "잡담", notification: .off, seq: 1, updatedAt: hourAgo),
        ]
        h.send(.connected)
        h.advance(by: 1)
        #expect(h.shown.elements.isEmpty && h.sync.recentNotifications.map(\.channelSeq) == [3])
        h.post(h.entry(5))
        h.advance(by: 1)
        #expect(h.sync.recentNotifications.map(\.channelSeq) == [5, 3])
        let key = RoomRuleTarget.accountKey("101", accountDiscriminator: Harness.account(for: 1))
        #expect(h.sync.recentNotifications.map(\.roomRuleKey) == [key, key])
        h.send(.disconnected)
        h.accountGeneration.value = 2
        h.fetcher.directory.value = []
        h.send(.connected)
        #expect(h.sync.recentNotifications.isEmpty)
    }

    // MARK: Threads

    @Test("Threads that changed while disconnected are found through their parent rooms, only if any thread is unread", arguments: [true, false])
    func missedThreads(hasUnread: Bool) {
        let h = Harness()
        h.connect()
        h.advance(by: 60)
        h.send(.disconnected)
        h.advance(by: 60)
        func root(_ seq: Int64, room: String = "101", thread: String, changedAgo: TimeInterval) -> DoorayChannelLogEntry {
            var entry = h.entry(seq, room: room, at: h.clock.now().addingTimeInterval(-3_600))
            entry.threadChannelId = thread
            entry.threadUpdatedAt = h.clock.now().addingTimeInterval(-changedAgo)
            return entry
        }
        h.record(root(1, thread: "301", changedAgo: 30))
        h.record(root(2, thread: "302", changedAgo: 90))
        h.record(root(1, room: "102", thread: "303", changedAgo: 30))
        h.fetcher.hasUnreadThreads.value = hasUnread
        let requests = h.fetcher.logRequests.elements.count
        h.send(.connected)
        #expect(h.threadCandidates.elements == (hasUnread ? ["301"] : []))
        #expect(h.fetcher.logRequests.elements.count - requests == (hasUnread ? 1 : 0))
        // Each gap is searched once.
        h.send(.settingsChanged)
        #expect(h.fetcher.logRequests.elements.count - requests == (hasUnread ? 1 : 0))
    }
}

@Suite("Server connection status")
struct ServerConnectionMonitorTests {
    @Test("A short interruption is not reported, a lasting one is, and only until messages arrive again")
    func interruption() {
        let h = RoomFeedHarness()
        h.monitor.connecting()
        #expect(h.monitor.currentStatus == .connecting)
        h.connect()
        #expect(h.monitor.currentStatus == .connected)
        let changes = LockedArray<ServerConnectionStatus>()
        h.monitor.onStatusChanged = { changes.append($0) }
        h.send(.disconnected)
        h.advance(by: 9)
        h.send(.connected)
        h.advance(by: 60)
        #expect(changes.elements.isEmpty)
        h.send(.disconnected)
        h.advance(by: 10)
        h.send(.connected)
        #expect(changes.elements == [.reconnecting, .connected])
    }

    @Test("A room list that cannot be loaded is as good as no connection")
    func missingDirectory() {
        let h = RoomFeedHarness()
        h.fetcher.directory.value = nil
        h.monitor.connecting()
        h.send(.connected)
        h.advance(by: 10)
        #expect(h.monitor.currentStatus == .reconnecting)
    }

    @Test("A missing session is reported at once and cleared by the first attempt that has one")
    func signedOut() {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let monitor = ServerConnectionMonitor(scheduler: scheduler)
        monitor.connecting()
        monitor.failed(isSignedIn: false)
        #expect(monitor.currentStatus == .signedOut)
        scheduler.advance(by: 60)
        #expect(monitor.currentStatus == .signedOut)
        monitor.failed(isSignedIn: true)
        #expect(monitor.currentStatus == .reconnecting)
        monitor.ready(hasRoomSettings: true)
        #expect(monitor.currentStatus == .connected)
        // While the display sleeps the socket is off on purpose.
        monitor.connecting()
        monitor.paused()
        scheduler.advance(by: 60)
        #expect(monitor.currentStatus == .connected)
    }
}
