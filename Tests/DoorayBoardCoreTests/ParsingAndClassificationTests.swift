import DoorayBoardCore
import Foundation
import Testing

@Suite("Parsing, Classification, DeepLink & Snooze")
struct ParsingAndClassificationTests {
    // MARK: - §1.1 Text Normalization & MessageParser

    @Test("DoorayTextNormalizer strips mention markdown links cleanly")
    func normalizeMentions() {
        let norm = DoorayTextNormalizer.normalizeMentions("확인 부탁 [@김개발](dooray://123/members/456)")
        #expect(norm == "확인 부탁 @김개발")
    }

    @Test("MessageParser extracts Dooray! bot sender with exclamation mark and trims body")
    func parseDoorayBotSender() {
        let parsed = MessageParser.parse(body: "Dooray! 업무: 새 댓글이 등록되었습니다")
        #expect(parsed.sender == "Dooray! 업무")
        #expect(parsed.cleanBody == "새 댓글이 등록되었습니다")
    }

    @Test("MessageParser rejects prose Re:, TODO:, and clock prefixes as senders")
    func rejectProseAndTimestampSenders() {
        let proseParse = MessageParser.parse(body: "Re: 내일 일정 공유합니다")
        #expect(proseParse.sender == nil)

        let todoParse = MessageParser.parse(body: "TODO: 배포 체크리스트 확인")
        #expect(todoParse.sender == nil)

        let timeParse = MessageParser.parse(body: "14:00: 회의 시작합니다")
        #expect(timeParse.sender == nil)
    }

    @Test("MessageParser extracts human sender before markdown code fence and strips fence markers")
    func parseCodeFenceMessage() {
        let fenceParse = MessageParser.parse(body: "박리드: ```swift\nlet x = 1\n```")
        #expect(fenceParse.sender == "박리드")
        #expect(fenceParse.cleanBody == "let x = 1")
    }

    // MARK: - §1.2 Priority Classification & MentionHighlighter

    @Test("NotificationClassifier classifies bot, dm, group, and keyword-promoted mention")
    func priorityClassification() {
        let botParse = MessageParser.parse(body: "Dooray! 업무: 새 댓글이 등록되었습니다")
        #expect(
            NotificationClassifier.classify(
                title: "Dooray! 업무",
                rawBody: botParse.cleanBody,
                parsedSender: botParse.sender,
                rule: MentionRule()
            ) == .bot
        )
        #expect(
            NotificationClassifier.classify(
                title: "이디자인",
                rawBody: "잠시 통화 가능하신가요?",
                parsedSender: nil,
                rule: MentionRule()
            ) == .dm
        )
        #expect(
            NotificationClassifier.classify(
                title: "장애 알람방",
                rawBody: "확인했습니다",
                parsedSender: "박리드",
                rule: MentionRule()
            ) == .group
        )
        #expect(
            NotificationClassifier.classify(
                title: "Dooray! News",
                rawBody: "댓글에 @김개발 멘션",
                parsedSender: nil,
                rule: MentionRule(keywords: ["@김개발"])
            ) == .mention
        )
    }

    @Test("MentionHighlighter respects Unicode scalar boundaries for @All/@Channel")
    func mentionHighlighterBoundaries() {
        let highlighter = MentionHighlighter()
        let rule = MentionRule(keywords: ["@김개발"], includeChannelMention: true)

        #expect(highlighter.matchRanges(in: "contact dev@all.com for info", rule: rule).isEmpty)

        let matches = highlighter.matchRanges(in: "긴급 공지 @All 확인해주세요", rule: rule)
        #expect(matches.count == 1)
        #expect(matches.first == TextRange(utf16Location: 6, utf16Length: 4))
    }

    @Test("NotificationClassifier.makeNotification parses body and promotes attachment mentions")
    func makeNotificationParsesAndPromotesAttachment() {
        let att = NotificationAttachment(
            title: "플랫폼개발팀/101",
            text: "@김개발 확인 부탁드립니다.",
            titleLink: "https://example.dooray.com/task/101",
            colorHex: "#6a7dd0"
        )
        let notif = NotificationClassifier.makeNotification(
            recId: 7,
            title: "Dooray! News",
            subtitle: nil,
            body: "Dooray! 업무: [@김개발](dooray://1/members/2) 확인",
            deliveredDate: Date(timeIntervalSince1970: 1_796_173_200),
            isTest: false,
            channelId: "1234",
            attachment: att,
            rule: MentionRule(keywords: ["@김개발"])
        )
        #expect(notif.sender == "Dooray! 업무")
        #expect(notif.cleanBody == "@김개발 확인")
        #expect(notif.priority == .mention)

        let botWithMentionOnlyInAttachment = NotificationClassifier.makeNotification(
            recId: 8,
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: Date(timeIntervalSince1970: 1_796_173_200),
            isTest: false,
            channelId: "1234",
            attachment: att,
            rule: MentionRule(keywords: ["@김개발"])
        )
        #expect(botWithMentionOnlyInAttachment.priority == .mention)
    }

    // MARK: - §1.3 DeepLinkValidator & Attachment URL Validation

    @Test("DeepLinkValidator sanitizes domains, validates strict ASCII digits, and builds URLs")
    func deepLinkValidation() {
        #expect(DeepLinkValidator.sanitizeDomain("https://example.dooray.com/") == "example.dooray.com")
        #expect(DeepLinkValidator.sanitizeDomain("bad host!name") == nil)
        #expect(DeepLinkValidator.isStrictAsciiDigits("4218237920827996422"))
        #expect(!DeepLinkValidator.isStrictAsciiDigits("1234?foo=bar"))

        let url = DeepLinkValidator.buildChannelURL(
            domain: "https://example.dooray.com/",
            channelId: "4218237920827996422",
            memberId: "998877"
        )
        #expect(url?.absoluteString == "dooray-messenger-pubo://example.dooray.com/messenger/channel/4218237920827996422?memberId=998877")
        #expect(DeepLinkValidator.buildChannelURL(domain: "bad host!", channelId: "123", memberId: "456") == nil)
        #expect(DeepLinkValidator.buildChannelURL(domain: "example.dooray.com", channelId: "demo-dm", memberId: "456") == nil)
    }

    @Test("NotificationAttachment.validLinkURL allows http/https and rejects javascript/file schemes")
    func attachmentValidLinkURL() {
        let httpAtt = NotificationAttachment(title: "t", text: nil, titleLink: "https://example.dooray.com/task/1", colorHex: "#6a7dd0")
        let jsAtt = NotificationAttachment(title: "t", text: nil, titleLink: "javascript:alert(1)", colorHex: nil)
        let fileAtt = NotificationAttachment(title: "t", text: nil, titleLink: "file:///etc/passwd", colorHex: nil)

        #expect(httpAtt.validLinkURL != nil)
        #expect(jsAtt.validLinkURL == nil)
        #expect(fileAtt.validLinkURL == nil)
    }

    // MARK: - §1.4 Contextual Snooze & Quiet Hours

    @Test("ContextualSnoozeHelper computes time-of-day options and formats wake times deterministically")
    func contextualSnoozeAndQuietHours() throws {
        let cal = FakeCalendar().calendar
        let morning = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10, minute: 0)))
        let afternoon = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15, minute: 0)))
        let evening = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 19, minute: 0)))

        #expect(ContextualSnoozeHelper.options(now: morning, calendar: cal).count == 3)
        #expect(ContextualSnoozeHelper.options(now: afternoon, calendar: cal).count == 2)

        let eveOpts = ContextualSnoozeHelper.options(now: evening, calendar: cal)
        #expect(eveOpts.count == 1)
        #expect(eveOpts.first?.title == "내일 오전 9시 (내일 09:00)")

        let sameDayWake = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 14, minute: 0)))
        let nextDayWake = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9, minute: 0)))
        let laterWake = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 9, minute: 30)))

        #expect(ContextualSnoozeHelper.formatWakeTime(sameDayWake, relativeTo: morning, calendar: cal) == "14:00")
        #expect(ContextualSnoozeHelper.formatWakeTime(nextDayWake, relativeTo: morning, calendar: cal) == "내일 09:00")
        #expect(ContextualSnoozeHelper.formatWakeTime(laterWake, relativeTo: morning, calendar: cal) == "12/5 09:30")

        let weekendSat = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 12, minute: 0)))
        #expect(QuietHoursOption.weekdays9to18.isQuiet(at: weekendSat, calendar: cal))
    }
}
