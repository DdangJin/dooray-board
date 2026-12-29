import DoorayBoardCore
import Foundation
import Testing

@Suite("Parsing, Classification, DeepLink & Snooze")
struct ParsingAndClassificationTests {
    @Test("A room name, sender name and colon in prose are not sender or bot evidence")
    func noTextualIdentity() {
        let message = NotificationClassifier.makeNotification(
            title: "Dooray! News", subtitle: nil, body: "Grafana: literal",
            deliveredDate: .distantPast, isTest: false, channelId: "101", rule: MentionRule()
        )
        #expect(message.priority == .group)
        #expect(message.sender == nil)
        #expect(message.cleanBody == "Grafana: literal")
        #expect(ChannelTitleFormatter.displayTitle("A | B", hidingThreadTopic: true) == "A | B")
    }
    // MARK: - §1.1 Text Normalization & MessageParser

    @Test("DoorayTextNormalizer strips mention markdown links cleanly")
    func normalizeMentions() {
        let norm = DoorayTextNormalizer.normalizeMentions("확인 부탁 [@김개발](dooray://123/members/456)")
        #expect(norm == "확인 부탁 @김개발")
    }

    @Test(arguments: ["김개발: 확인", "DEV/OPS: 14:00", "Dooray! 업무: 보고", "```key: value```", "Alex `nickname: test`", "TODO: 작업"])
    func literalPrefixes(body: String) {
        #expect(MessageParser.cleanBodyPreservingPrefix(body) == body)
    }

    @Test("Code fences preserve literal text while prose mentions are normalized")
    func preservedCode() {
        let body = "  [@팀](dooray://1/members/2)\r\n```\r\n  [@팀](dooray://1/members/2)\r\n```\r\n[사진] report.png"
        #expect(MessageParser.cleanBodyPreservingPrefix(body) == "@팀\n  [@팀](dooray://1/members/2)\n[사진] report.png")
    }

    @Test(arguments: [(MessageKind.dm, PriorityTier.dm), (.group, .group), (.bot, .bot)])
    func explicitKindSurvivesPresentation(kind: MessageKind, priority: PriorityTier) {
        for title in ["Dooray! News", "개발방 | 주제", "Alex"] {
            for sender in [nil, "Grafana", "김개발"] as [String?] {
                let message = NotificationClassifier.makeNotification(
                    title: title, subtitle: nil, body: "GitHub Bot", deliveredDate: .distantPast,
                    isTest: false, rule: MentionRule(), explicitSender: sender, messageKind: kind
                )
                #expect(message.priority == priority)
                #expect(message.sender == sender)
                let mentioned = NotificationClassifier.makeNotification(
                    title: title, subtitle: nil, body: "@팀", deliveredDate: .distantPast,
                    isTest: false, rule: MentionRule(keywords: ["@팀"]), explicitSender: sender, messageKind: kind
                )
                #expect(mentioned.messageKind == kind && mentioned.priority == .mention)
            }
        }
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

    @Test("Priority matches the highlighted ranges across case, boundaries and Unicode")
    func priorityAndHighlightsAgree() {
        let rule = MentionRule(keywords: [" DEPLOY ", "ops OPS", "Straße", "@팀", "café"], includeChannelMention: true)
        for text in ["deploy", "xdeploy", "deploy.dev", "DEPloY.", "dev@all.com", "@AlL", "@CHANNEL",
                     "xOPS OPS OPS", "STRASSE", "@팀장", "cafe\u{301}", "배포 Deploy", "deploy\u{301}", "none"] {
            let highlighted = !MentionHighlighter.matchRanges(in: text, rule: rule).isEmpty
            #expect(MentionHighlighter.containsMatch(in: text, rule: rule) == highlighted)
        }
    }

    @Test("Ordinary prose and special lines keep distinct formatting rules")
    func singleLineFormatting() {
        #expect(MessageParser.cleanBodyPreservingPrefix("  ```swift") == "")
        #expect(MessageParser.cleanBodyPreservingPrefix("````") == "")
        #expect(MessageParser.cleanBodyPreservingPrefix("첫 줄\r\n둘째 줄") == "첫 줄\n둘째 줄")
        #expect(MessageParser.cleanBodyPreservingPrefix("\u{00a0}Deploy\t") == "Deploy")
        #expect(MessageParser.cleanBodyPreservingPrefix("ping [@팀](dooray://1/members/2)") == "ping @팀")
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
            title: "Dooray! News",
            subtitle: nil,
            body: "[@김개발](dooray://1/members/2) 확인",
            deliveredDate: Date(timeIntervalSince1970: 1_796_173_200),
            isTest: false,
            channelId: "1234",
            attachment: att,
            rule: MentionRule(keywords: ["@김개발"]),
            explicitSender: "Dooray! 업무", channelSeq: 1, messageKind: .bot
        )
        #expect(notif.sender == "Dooray! 업무")
        #expect(notif.cleanBody == "@김개발 확인")
        #expect(notif.priority == .mention)

        let botWithMentionOnlyInAttachment = NotificationClassifier.makeNotification(
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: Date(timeIntervalSince1970: 1_796_173_200),
            isTest: false,
            channelId: "1234",
            attachment: att,
            rule: MentionRule(keywords: ["@김개발"]),
            channelSeq: 2, messageKind: .bot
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

        // Weekend contextual snooze (Friday evening / Saturday / Sunday) proposes next Monday 09:00
        let fridayEvening = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 18, minute: 0)))
        let friOpts = ContextualSnoozeHelper.options(now: fridayEvening, calendar: cal)
        #expect(friOpts.count == 1)
        #expect(friOpts.first?.title == "월요일 오전 9시 (12/7 09:00)")

        let satMorning = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 10, minute: 0)))
        let satOpts = ContextualSnoozeHelper.options(now: satMorning, calendar: cal)
        #expect(satOpts.last?.title == "월요일 오전 9시 (12/7 09:00)")

        let sunEvening = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 20, minute: 0)))
        let sunOpts = ContextualSnoozeHelper.options(now: sunEvening, calendar: cal)
        #expect(sunOpts.count == 1)
        #expect(sunOpts.first?.title == "월요일 오전 9시 (내일 09:00)")
    }

    @Test("SwipeTriagePolicy evaluates horizontal swipes, snooze availability, vertical guard, and clamps visual offset")
    func swipeTriagePolicyEvaluation() {
        #expect(SwipeTriagePolicy.evaluate(accumulatedDeltaX: 80, accumulatedDeltaY: 10, allowSnooze: true) == .dismiss)
        let halfHour: TimeInterval = 30 * 60
        #expect(SwipeTriagePolicy.evaluate(accumulatedDeltaX: -80, accumulatedDeltaY: 10, allowSnooze: true) == .snooze(halfHour))
        #expect(SwipeTriagePolicy.evaluate(accumulatedDeltaX: -80, accumulatedDeltaY: 10, allowSnooze: false) == .none)
        #expect(SwipeTriagePolicy.evaluate(accumulatedDeltaX: 50, accumulatedDeltaY: 0, allowSnooze: true) == .none)
        #expect(SwipeTriagePolicy.evaluate(accumulatedDeltaX: 90, accumulatedDeltaY: 80, allowSnooze: true) == .none)
        #expect(SwipeTriagePolicy.clampedVisualOffset(for: 200, maxOffset: 24) == 24)
        #expect(SwipeTriagePolicy.clampedVisualOffset(for: -200, maxOffset: 24) == -24)
    }

    @Test("Only explicit media requests previews", arguments: [nil, MediaKind.photo, .sticker])
    func onlyMissingPicturesAreFetched(kind: MediaKind?) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func message(seq: Int64? = 7, isTest: Bool = false, attachment: NotificationAttachment? = nil) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                title: "운영 현황", subtitle: nil, body: "[사진] a.png", deliveredDate: now, isTest: isTest,
                channelId: "9001", attachment: attachment, rule: MentionRule(), explicitSender: "김개발",
                channelSeq: seq, mediaKind: kind
            )
        }
        #expect(NotificationClassifier.shouldEnrich(message()) == (kind != nil))
        // The picture is looked up by its sequence.
        #expect(!NotificationClassifier.shouldEnrich(message(seq: nil)))
        #expect(!NotificationClassifier.shouldEnrich(message(isTest: true)))
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        #expect(!NotificationClassifier.shouldEnrich(message(attachment: preview)))
    }

    @Test("A parent name may itself contain separators")
    func explicitThreadParent() {
        let thread = ThreadIdentity(channelId: "2", parentChannelId: "1", parentRoom: "A | B", topic: "C")
        #expect(ChannelTitleFormatter.displayTitle("A | B | C", hidingThreadTopic: true, thread: thread) == "A | B")
        let reply = NotificationClassifier.makeNotification(
            title: "Alerts", subtitle: nil, body: "Grafana: restart", deliveredDate: .distantPast,
            isTest: false, rule: MentionRule(), thread: thread, messageKind: .dm
        )
        #expect(reply.messageKind == .group && reply.priority == .group)
    }

    @Test("Conversation IDs separate rooms and the parser preserves explicit senders")
    func conversationIdentityAndExplicitSender() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let threadA = DoorayNotification(
            title: "질문방 | 같은 주제", subtitle: nil, body: "a", deliveredDate: now,
            isTest: false, channelId: "9201",
            thread: ThreadIdentity(channelId: "9201", parentChannelId: "9200", parentRoom: "질문방", topic: "같은 주제"),
            channelSeq: 1
        )
        let threadB = DoorayNotification(
            title: "질문방 | 같은 주제", subtitle: nil, body: "b", deliveredDate: now,
            isTest: false, channelId: "9202",
            thread: ThreadIdentity(channelId: "9202", parentChannelId: "9200", parentRoom: "질문방", topic: "같은 주제"),
            channelSeq: 1
        )
        let parent = DoorayNotification(title: "질문방", subtitle: nil, body: "c", deliveredDate: now, isTest: false, channelId: "9200", channelSeq: 1)
        let renamedParent = DoorayNotification(title: "질문방 새이름", subtitle: nil, body: "d", deliveredDate: now, isTest: false, channelId: "9200", channelSeq: 2)
        let sameTitleRoom = DoorayNotification(title: "질문방", subtitle: nil, body: "e", deliveredDate: now, isTest: false, channelId: "9300", channelSeq: 1)
        #expect(threadA.isSameConversation(as: threadA))
        #expect(!threadA.isSameConversation(as: threadB))
        #expect(!threadA.isSameConversation(as: parent))
        // The room ID decides, whatever the title says.
        #expect(parent.isSameConversation(as: renamedParent))
        #expect(!parent.isSameConversation(as: sameTitleRoom))
        // Two test deliveries without room IDs remain separate even with the same title.
        let test = DoorayNotification(title: "질문방", subtitle: nil, body: "f", deliveredDate: now, isTest: true)
        #expect(!test.isSameConversation(as: DoorayNotification(title: "질문방", subtitle: nil, body: "g", deliveredDate: now, isTest: true)))
        #expect(!test.isSameConversation(as: parent))

        // Explicit sender with [외부] tag and body starting with "참고: " or "14:00: "
        let explicit = NotificationClassifier.makeNotification(
            title: "[팀] 플랫폼개발 | 작업 완료 안내",
            subtitle: nil,
            body: "참고: 14:00: 완료했습니다\n```\ncode\n```",
            deliveredDate: now,
            isTest: false,
            channelId: "9102",
            rule: MentionRule(),
            explicitSender: "[외부] 9팀 김개발",
            thread: ThreadIdentity(channelId: "9102", parentRoom: "[팀] 플랫폼개발", topic: "작업 완료 안내"),
            channelSeq: 1
        )
        #expect(explicit.sender == "[외부] 9팀 김개발")
        #expect(explicit.cleanBody == "참고: 14:00: 완료했습니다\ncode")
        #expect(explicit.isThread)
        #expect(explicit.threadComponents?.parentRoom == "[팀] 플랫폼개발")
        #expect(explicit.threadComponents?.threadTopic == "작업 완료 안내")
        #expect(explicit.priority == .group)

        let card = ChannelCard(channelId: explicit.channelId, title: explicit.title, messages: [explicit])
        #expect(card.isThread)
        #expect(card.threadComponents?.parentRoom == "[팀] 플랫폼개발")
    }

}
