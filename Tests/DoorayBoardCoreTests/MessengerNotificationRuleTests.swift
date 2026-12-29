import Foundation
import Testing
@testable import DoorayBoardCore

@Suite("Messenger notification rule")
struct MessengerNotificationRuleTests {
    private typealias Rule = MessengerNotificationRule
    private typealias Span = Rule.ReceiveWindow.Span

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }()

    /// 2026-12-27 is a Sunday.
    private static func date(day: Int, _ hour: Int, _ minute: Int, second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    private func suppression(
        _ message: Rule.Message = .init(), in conversation: Rule.Conversation = .room(notification: .on),
        account: Rule.Account? = .init(desktopNotifications: .on), at now: Date = date(day: 29, 12, 0)
    ) -> Rule.Suppression? {
        Rule.suppression(of: message, in: conversation, account: account, now: now, calendar: Self.calendar)
    }

    @Test func aMessageInARoomThatNotifiesIsShown() {
        #expect(suppression() == nil)
        #expect(suppression(in: .thread(isFollowing: true, parentNotification: .on)) == nil)
    }

    @Test func eachMessageConditionNamesItsReason() {
        #expect(suppression(.init(isOwn: true)) == .ownMessage)
        #expect(suppression(.init(isSystem: true)) == .systemMessage)
        #expect(suppression(.init(isReasoning: true)) == .reasoning)
        #expect(suppression(.init(hasContent: false)) == .empty)
    }

    @Test func settingsThatAreOffSuppressEvenAMention() {
        let mention = Rule.Message(mentionsViewer: true)
        #expect(suppression(mention, account: .init(desktopNotifications: .off)) == .notificationsOff)
        #expect(suppression(mention, in: .room(notification: .off)) == .roomOff)
        #expect(suppression(mention, in: .thread(isFollowing: true, parentNotification: .off)) == .roomOff)
    }

    @Test func withoutARoomsSettingOnlyDirectMessagesAndMentionsAreShown() {
        #expect(suppression(in: .room(notification: .unknown), account: nil) == .settingUnknown)
        #expect(suppression(in: .room(notification: .unknown, isDirect: true), account: nil) == nil)
        #expect(suppression(.init(mentionsViewer: true), in: .room(notification: .unknown), account: nil) == nil)
        #expect(suppression(in: .room(notification: .off, isDirect: true)) == .roomOff)
    }

    @Test func otherUnreadSettingsCountAsOn() {
        #expect(suppression(account: .init(desktopNotifications: .unknown)) == nil)
        #expect(suppression(in: .thread(isFollowing: true, parentNotification: .unknown)) == nil)
    }

    @Test func onlyAMentionReachesAThreadThatIsNotFollowed() {
        let thread = Rule.Conversation.thread(isFollowing: false, parentNotification: .on)
        #expect(suppression(in: thread) == .notFollowing)
        #expect(suppression(.init(mentionsViewer: true), in: thread) == nil)
    }

    @Test func theFirstConditionInDeclarationOrderIsReported() {
        var message = Rule.Message(isOwn: true, isSystem: true, isReasoning: true, hasContent: false)
        let thread = Rule.Conversation.thread(isFollowing: false, parentNotification: .off)
        let closed = Rule.ReceiveWindow(schedule: .custom([:]))
        func reason(_ conversation: Rule.Conversation, _ desktop: Rule.Setting) -> Rule.Suppression? {
            suppression(message, in: conversation, account: .init(desktopNotifications: desktop, receiveWindow: closed))
        }
        #expect(reason(thread, .off) == .ownMessage)
        message.isOwn = false
        #expect(reason(thread, .off) == .systemMessage)
        message.isSystem = false
        #expect(reason(thread, .off) == .reasoning)
        message.isReasoning = false
        #expect(reason(thread, .off) == .empty)
        message.hasContent = true
        #expect(reason(thread, .off) == .notificationsOff)
        #expect(reason(thread, .on) == .roomOff)
        #expect(reason(.thread(isFollowing: false, parentNotification: .on), .on) == .notFollowing)
        #expect(reason(.thread(isFollowing: true, parentNotification: .on), .on) == .outsideReceiveTime)
    }

    @Test(arguments: [
        (date(day: 29, 8, 59, second: 59), false), (date(day: 29, 9, 0), true),
        (date(day: 29, 18, 0, second: 59), true), (date(day: 29, 18, 1), false),
    ])
    func receiveTimeIncludesBothBoundaryMinutes(now: Date, isShown: Bool) {
        let window = Rule.ReceiveWindow(schedule: .daily(Span(startMinute: 540, endMinute: 1_080)))
        let result = suppression(account: .init(desktopNotifications: .on, receiveWindow: window), at: now)
        #expect(result == (isShown ? nil : .outsideReceiveTime))
    }

    @Test func receiveTimeFollowsTheConfiguredDays() {
        func isShown(_ schedule: Rule.ReceiveWindow.Schedule, day: Int) -> Bool {
            suppression(account: .init(desktopNotifications: .on, receiveWindow: .init(schedule: schedule)),
                        at: Self.date(day: day, 12, 0)) == nil
        }
        let allDay = Span(startMinute: 0, endMinute: 1_439)
        #expect((26...29).map { isShown(.weekdays(allDay), day: $0) } == [false, false, true, true])
        #expect((26...29).map { isShown(.daily(allDay), day: $0) } == [true, true, true, true])
        // Only Sunday is configured.
        #expect((26...29).map { isShown(.custom([1: allDay]), day: $0) } == [false, true, false, false])
        #expect(!isShown(.daily(Span(startMinute: 1_080, endMinute: 540)), day: 29))
    }
}
