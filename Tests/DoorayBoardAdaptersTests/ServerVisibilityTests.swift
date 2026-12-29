@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

struct ServerVisibilityTests {
    private let identity = ThreadIdentity(channelId: "301", parentChannelId: "201", parentRoom: "Private room", topic: "Private topic")

    private func message(_ text: String, rule: MentionRule = MentionRule(),
                         visibility: MessengerNotificationRule.ContentVisibility = .nothing,
                         thread: Bool = true, attachment: NotificationAttachment? = nil) -> DoorayNotification {
        let row = DoorayChannelLogEntry(id: "1", channelId: "301", seq: 1, type: 2, senderId: "7", senderName: "Build",
                                        sentAt: .distantPast, text: text, isBotMessage: true, attachment: attachment)
        return ServerMessageFactory.notification(
            for: row, title: "Private room", thread: thread ? identity : nil, isDirect: false, viewerId: "42", sender: row.senderName,
            mentionRule: rule, scope: .init(tenantHost: nil, accountGeneration: nil, accountDiscriminator: nil), visibility: visibility
        )
    }

    @Test(arguments: [false, true])
    func hiddenReplySurvivesConfirmationAndEdits(confirmFirst: Bool) throws {
        let clock = FakeClock()
        let engine = BoardEngine(clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(),
                                 scheduler: FakeScheduler(clock: clock))
        let item = message("Private text")
        if confirmFirst { engine.confirmThreads([identity]) }
        engine.show(item)
        if !confirmFirst { engine.confirmThreads([identity]) }
        engine.applyMessageChange(.init(channelId: "301", seq: 1, kind: .edited("Private edit")), tenantHost: nil, accountGeneration: nil)
        let shown = try #require(engine.snapshot.cards.first?.messages.first)
        #expect(shown.thread?.parentRoom == "Dooray! Messenger")
        #expect(shown.thread?.topic == "글타래")
        #expect(shown.thread?.parentChannelId == "201")
        #expect(shown.revision?.editedText == nil)
        engine.applyMessageChange(.init(channelId: "301", seq: 1, kind: .deleted), tenantHost: nil, accountGeneration: nil)
        #expect(engine.snapshot.cards.first?.messages.first?.revision == MessageRevision(isDeleted: true))
    }

    @Test(arguments: [false, true])
    func recallKeepsStricterCopyAndRejectsLatePreview(hiddenFirst: Bool) throws {
        let clock = FakeClock()
        let engine = BoardEngine(clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(),
                                 scheduler: FakeScheduler(clock: clock))
        let preview = NotificationAttachment(title: "Private preview", text: nil, titleLink: nil, colorHex: nil)
        let hidden = message("Private text")
        let original = message("Private text", visibility: .everything, attachment: preview)
        let first = hiddenFirst ? hidden : original
        engine.show(first)
        let rows = engine.recentHistory(fallbackCandidates: [hiddenFirst ? original : hidden])
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.title == "Dooray! Messenger")
        #expect(row.sender == nil)
        #expect(row.thread?.topic == "글타래")
        #expect(row.snippet == "새 댓글이 도착했습니다.")
        if hiddenFirst {
            let result = engine.applyAttachment(notificationId: hidden.id, channelId: "301", attachment: preview)
            #expect(!result.applied)
            #expect(engine.snapshot.cards.first?.messages.first?.attachment == nil)
        }
    }

    @Test(arguments: [MessengerNotificationRule.ContentVisibility.senderOnly, .nothing])
    func hiddenMentionsUseOnlyServerContent(visibility: MessengerNotificationRule.ContentVisibility) {
        let rule = MentionRule(keywords: ["outage"])
        let reply = message("outage", rule: rule, visibility: visibility)
        #expect(reply.priority == .mention)
        #expect(reply.messageKind == .bot)
        #expect(reply.body == "새 댓글이 도착했습니다.")
        let attachment = NotificationAttachment(title: "outage", text: nil, titleLink: nil, colorHex: nil)
        let room = message("ok", rule: rule, visibility: visibility, thread: false, attachment: attachment)
        #expect(room.priority == .mention)
        #expect(room.attachment == nil)
        #expect(room.botSenderID == nil)
        for thread in [false, true] {
            let placeholder = message("ok", visibility: visibility, thread: thread).cleanBody
            let other = message("ok", rule: MentionRule(keywords: [placeholder]), visibility: visibility, thread: thread)
            #expect(other.priority == .bot)
        }
    }
}
