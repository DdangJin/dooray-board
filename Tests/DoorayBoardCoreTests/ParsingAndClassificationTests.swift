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

        for prefix in ["시간", "장소", "제목", "오류", "원인", "결과", "일정", "내용", "링크", "문의"] {
            let parsed = MessageParser.parse(body: "\(prefix): 확인 부탁드립니다")
            #expect(parsed.sender == nil)
        }
    }

    @Test("MessageParser extracts human sender before markdown code fence and strips fence markers")
    func parseCodeFenceMessage() {
        let fenceParse = MessageParser.parse(body: "박리드: ```swift\nlet x = 1\n```")
        #expect(fenceParse.sender == "박리드")
        #expect(fenceParse.cleanBody == "let x = 1")
    }

    @Test("MessageParser keeps an introduction before an upload line in the body",
          arguments: ["Intro\nAlex: [사진] a.png", "Intro\nAlex: [사진] a.png\nCaption"])
    func uploadLineAfterIntroductionIsBody(body: String) {
        let parsed = MessageParser.parse(body: body)
        #expect(parsed.sender == nil)
        #expect(parsed.cleanBody == body)
    }

    @Test("MessageParser extracts only the first-line sender and keeps later body lines")
    func firstLineSenderAndUploadControls() {
        let prose = MessageParser.parse(body: "Intro\nAlex: Plain text\nCaption")
        #expect(prose.sender == nil)
        #expect(prose.cleanBody == "Intro\nAlex: Plain text\nCaption")

        let group = MessageParser.parse(body: "Alex: Intro\nSam: [사진] a.png\nCaption")
        #expect(group.sender == "Alex")
        #expect(group.cleanBody == "Intro\nSam: [사진] a.png\nCaption")

        let namedUpload = MessageParser.parse(body: "Alex: [사진] a  b.png ")
        #expect(namedUpload.sender == "Alex")
        #expect(namedUpload.cleanBody == "[사진] a  b.png ")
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
            title: "Dooray! News",
            subtitle: nil,
            body: "Dooray! 업무: [@김개발](dooray://1/members/2) 확인",
            deliveredDate: Date(timeIntervalSince1970: 1_796_173_200),
            isTest: false,
            channelId: "1234",
            attachment: att,
            rule: MentionRule(keywords: ["@김개발"]),
            channelSeq: 1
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
            channelSeq: 2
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

    // MARK: - §1.5 ChannelTitleMatcher (Thread & Truncated Title Resolution)

    @Test("ChannelTitleMatcher matches normalized, multi-tenant, and truncated thread titles safely")
    func channelTitleMatcherBehavior() {
        let fullThread = "서버 배포 도구 (DEPLOY/CI) | [릴리즈 작업 TASK-412](https://example.dooray.com/task/412)에서 배포 전 검증이 정상적으로 완료되었는지 담당자 확인 요청드립니다. 추가 확인 사항 포함 긴 글타래 본문 요약입니다."
        #expect(fullThread.utf16.count > 128)
        let truncated128 = String(fullThread.prefix(128))
        let parentRoom = "서버 배포 도구 (DEPLOY/CI)"

        #expect(ChannelTitleMatcher.titlesMatch(fullThread, fullThread))
        #expect(ChannelTitleMatcher.titlesMatch("방 | 첫줄\n둘째줄", "방 | 첫줄   둘째줄"))
        #expect(ChannelTitleMatcher.titlesMatch("[DEMO] 방 | 내용", "방 | 내용"))
        #expect(ChannelTitleMatcher.titlesMatch(truncated128, fullThread))
        #expect(ChannelTitleMatcher.titlesMatch("[DEMO] " + truncated128, fullThread))

        // Safety guards: parent room must never match thread, and two short distinct threads must not match
        #expect(!ChannelTitleMatcher.titlesMatch(parentRoom, fullThread))
        #expect(!ChannelTitleMatcher.titlesMatch("방 | 메시지A", "방 | 메시지B"))

        #expect(ChannelTitleMatcher.parentRoomTitle(fromThreadTitle: fullThread) == parentRoom)
        #expect(ChannelTitleMatcher.parentRoomTitle(fromThreadTitle: parentRoom) == nil)
    }

    @Test("MessageParser allows internal slash in sender names while rejecting paths, URLs, and dates; classifier avoids false DM")
    func slashSendersGroupSystemMessagesAndDoorayBotTitles() {
        // Internal '/' in sender prefix -> group chat, NOT DM
        let devOpsParsed = MessageParser.parse(body: "DEV/OPS: 정기 점검이 완료되었습니다")
        #expect(devOpsParsed.sender == "DEV/OPS")
        #expect(devOpsParsed.cleanBody == "정기 점검이 완료되었습니다")
        #expect(
            NotificationClassifier.classify(
                title: "DEV/OPS",
                rawBody: devOpsParsed.cleanBody,
                parsedSender: devOpsParsed.sender,
                rule: MentionRule()
            ) == .group
        )

        let deptParsed = MessageParser.parse(body: "김개발/플랫폼팀: 배포 완료했습니다")
        #expect(deptParsed.sender == "김개발/플랫폼팀")
        #expect(deptParsed.cleanBody == "배포 완료했습니다")
        #expect(
            NotificationClassifier.classify(
                title: "플랫폼팀",
                rawBody: deptParsed.cleanBody,
                parsedSender: deptParsed.sender,
                rule: MentionRule()
            ) == .group
        )

        let cicdParsed = MessageParser.parse(body: "CI/CD: 파이프라인 완료")
        #expect(cicdParsed.sender == "CI/CD")
        #expect(
            NotificationClassifier.classify(
                title: "릴리즈방",
                rawBody: cicdParsed.cleanBody,
                parsedSender: cicdParsed.sender,
                rule: MentionRule()
            ) == .group
        )

        // Reject invalid slash prefixes
        #expect(MessageParser.parse(body: "/usr/bin: not found").sender == nil)
        #expect(MessageParser.parse(body: "https://example.dooray.com: 443").sender == nil)
        #expect(MessageParser.parse(body: "ftp://host: ok").sender == nil)
        #expect(MessageParser.parse(body: "12/06: 회의 일정").sender == nil)
        #expect(MessageParser.parse(body: "2026/12/06: 배포").sender == nil)
        #expect(MessageParser.parse(body: "foo/: bar").sender == nil)

        // Group room Korean system events without sender prefix -> .group
        #expect(
            NotificationClassifier.classify(
                title: "플랫폼 개발방",
                rawBody: "김개발님이 대화방에 입장했습니다",
                parsedSender: nil,
                rule: MentionRule()
            ) == .group
        )
        #expect(
            NotificationClassifier.classify(
                title: "플랫폼 개발방",
                rawBody: "박리드님이 이디자인님을 초대했습니다",
                parsedSender: nil,
                rule: MentionRule()
            ) == .group
        )

        // Dooray! bot titles without sender prefix -> .bot
        #expect(
            NotificationClassifier.classify(
                title: "Dooray! 업무",
                rawBody: "새 댓글이 등록되었습니다",
                parsedSender: nil,
                rule: MentionRule()
            ) == .bot
        )
        #expect(
            NotificationClassifier.classify(
                title: "Dooray! 메일",
                rawBody: "새 메일이 도착했습니다",
                parsedSender: nil,
                rule: MentionRule()
            ) == .bot
        )

        // Real 1:1 DM stays .dm
        #expect(
            NotificationClassifier.classify(
                title: "이디자인",
                rawBody: "잠시 통화 가능하신가요?",
                parsedSender: nil,
                rule: MentionRule()
            ) == .dm
        )
    }

    @Test
    func firstLineInlineCodeWithColonIsNotASender() {
        let body = "```key: value```"
        let parsed = MessageParser.parse(body: body)
        #expect(parsed.sender == nil)
        #expect(parsed.cleanBody == body)
    }

    @Test
    func firstLineInlineCodeKeepsRealSenderPrefix() {
        let body = "```key: value```"
        let parsed = MessageParser.parse(body: "김개발: \(body)")
        #expect(parsed.sender == "김개발")
        #expect(parsed.cleanBody == body)
    }

    @Test(arguments: ["Alex ``nickname``", "Alex ``nickname`", "Alex `nickname"])
    func codeOutsideSenderColonKeepsPrefix(prefix: String) {
        let parsed = MessageParser.parse(body: "\(prefix): message\n` on the next line")
        #expect(parsed.sender == prefix)
        #expect(parsed.cleanBody == "message\n` on the next line")
    }

    @Test("Step 1 audit: multi-tenant cross-tenant collision prevented, tenant bot titles recognized, inline backticks preserved")
    func multiTenantCollisionTenantBotsAndInlineBackticks() {
        // Cross-tenant titles with different prefixes must NOT match
        #expect(!ChannelTitleMatcher.titlesMatch("[CORP-A] 공지", "[CORP-B] 공지"))

        // Single-side tenant prefix with truncation (> 120 raw UTF-16) still matches unprefixed full title
        let bodyLong = String(repeating: "가", count: 118)
        let prefixedTruncated = "[VERYLONGTENANT] " + String(bodyLong.prefix(111))
        #expect(prefixedTruncated.utf16.count > 120)
        #expect(ChannelTitleMatcher.titlesMatch(prefixedTruncated, bodyLong))

        // Cross-tenant truncated thread mismatch must NOT match
        #expect(!ChannelTitleMatcher.titlesMatch("[CORP-A] 방 | " + bodyLong, "[CORP-B] 방 | " + bodyLong))

        // Multi-tenant bot title classifies as .bot (not .dm)
        #expect(
            NotificationClassifier.classify(
                title: "[ACME] Dooray! News",
                rawBody: "새 공지가 등록되었습니다",
                parsedSender: nil,
                rule: MentionRule()
            ) == .bot
        )

        // Inline triple-backtick code is NOT stripped as a code fence delimiter
        let inlineCode = MessageParser.parse(body: "김개발: ```SELECT *``` @이디자인 확인 부탁")
        #expect(inlineCode.sender == "김개발")
        #expect(inlineCode.cleanBody == "```SELECT *``` @이디자인 확인 부탁")
        #expect(
            NotificationClassifier.classify(
                title: "개발방",
                rawBody: inlineCode.cleanBody,
                parsedSender: inlineCode.sender,
                rule: MentionRule(keywords: ["@이디자인"])
            ) == .mention
        )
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

    @Test("Standalone bot-sender bodies, group room/thread titles, and expanded group system events avoid false DM")
    func standaloneBotBodyGroupRoomTitleAndSystemEvents() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 1. Attachment-only bot body with no ": " -> .bot
        for botBody in ["Alert Monitor", "Deploy Bot", "GitHub Actions", "Grafana", "장애 알림봇", "일정 알리미"] {
            let notif = NotificationClassifier.makeNotification(
                title: "운영 현황 (플랫폼실)",
                subtitle: nil,
                body: botBody,
                deliveredDate: now,
                isTest: false,
                channelId: "9001",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(notif.priority == .bot, "Expected .bot for body '\(botBody)'")
        }

        // 2. False-positive guards: real 1:1 DMs stay .dm
        let realDMs: [(String, String)] = [
            ("이디자인", "잠시 통화 가능하신가요?"),
            ("김개발", "monitor 확인해주세요"),
            ("김개발", "github 링크 보냈어요"),
            ("김개발", "alert 떴는데 확인해줘"),
            ("김개발", "monitor"),
            ("김개발", "github"),
            ("김개발", "alert"),
            ("김개발", "robot"),
            ("[ACME] 이디자인", "확인 부탁드려요"),
            ("김개발 (플랫폼팀)", "점심 같이 드실래요?"),
        ]
        for (title, body) in realDMs {
            let notif = NotificationClassifier.makeNotification(
                title: title,
                subtitle: nil,
                body: body,
                deliveredDate: now,
                isTest: false,
                channelId: "9002",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(notif.priority == .dm, "Expected .dm for title='\(title)' body='\(body)'")
        }

        // 3. Group room / thread titles without sender prefix -> .group (not .dm)
        let groupTitles: [(String, String)] = [
            ("[팀] 백엔드 운영", "공유드립니다"),
            ("배포방 | 릴리즈 스레드", "확인 완료"),
            ("플랫폼 운영 대화방", "공지 확인"),
            ("백엔드 채널", "공유"),
        ]
        for (title, body) in groupTitles {
            let notif = NotificationClassifier.makeNotification(
                title: title,
                subtitle: nil,
                body: body,
                deliveredDate: now,
                isTest: false,
                channelId: "9003",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(notif.priority == .group, "Expected .group for title='\(title)' body='\(body)'")
        }

        // 4. Expanded Korean group system events without sender prefix -> .group
        for sysBody in ["김개발님이 나갔습니다", "공지를 등록했습니다", "투표가 종료되었습니다"] {
            let notif = NotificationClassifier.makeNotification(
                title: "프로젝트 알파",
                subtitle: nil,
                body: sysBody,
                deliveredDate: now,
                isTest: false,
                channelId: "9004",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(notif.priority == .group, "Expected .group for system body='\(sysBody)'")
        }

        // 5. Bot sender prefixes with monitor / 봇 / 알리미 -> .bot
        for botMsg in ["API Monitor: 헬스체크 실패", "배포 알림봇: 완료"] {
            let parsed = MessageParser.parse(body: botMsg)
            #expect(
                NotificationClassifier.classify(
                    title: "서비스 알람",
                    rawBody: parsed.cleanBody,
                    parsedSender: parsed.sender,
                    rule: MentionRule()
                ) == .bot
            )
        }

        // 6. Step 1: Human names containing "bot"/"hook" (Abbot, Talbot) and Korean [팀명] 홍길동 1:1 DM stay non-bot / DM
        #expect(!NotificationClassifier.isBotLike(title: "플랫폼방", parsedSender: "Abbot", rawBody: "확인했습니다"))
        #expect(!NotificationClassifier.isBotLike(title: "플랫폼방", parsedSender: "Talbot", rawBody: "확인했습니다"))
        #expect(
            NotificationClassifier.classify(
                title: "[플랫폼팀] 홍길동",
                rawBody: "점심 같이 드실래요?",
                parsedSender: nil,
                rule: MentionRule()
            ) == .dm
        )

        // 7. Step 1: Structured cadence/webhook bodies & multi-word topic/tech group titles avoid false DM
        for webhookBody in ["Daily-리포트", "Weekly_Summary", "Deploy-Prod", "Release-Alert"] {
            let webhookNotif = NotificationClassifier.makeNotification(
                title: "AI 업무 공유",
                subtitle: nil,
                body: webhookBody,
                deliveredDate: now,
                isTest: false,
                channelId: "9005",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(webhookNotif.priority == .bot, "Expected .bot for webhook body '\(webhookBody)'")
        }

        // An unknown hyphenated body in a group room stays a group message
        let customWebhook = NotificationClassifier.makeNotification(
            title: "플랫폼운영센터 AI 운영환...",
            subtitle: nil,
            body: "커스텀-웹훅",
            deliveredDate: now,
            isTest: false,
            channelId: "9006",
            rule: MentionRule(),
            channelSeq: 1
        )
        #expect(customWebhook.priority == .group)

        for groupRoom in ["플랫폼운영센터 AI 운영환...", "클라우드 인프라 운영 현황", "AI 업무 공유"] {
            let groupNotif = NotificationClassifier.makeNotification(
                title: groupRoom,
                subtitle: nil,
                body: "짧은 안내",
                deliveredDate: now,
                isTest: false,
                channelId: "9007",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(groupNotif.priority == .group, "Expected .group for title '\(groupRoom)'")
        }

        // Real 2-word English/Korean 1:1 DMs stay .dm
        for (dmTitle, dmBody) in [("Alice Park", "확인"), ("김개발 (플랫폼팀)", "넵"), ("[플랫폼팀] 홍길동", "잠시 통화 가능할까요?")] {
            let dmNotif = NotificationClassifier.makeNotification(
                title: dmTitle,
                subtitle: nil,
                body: dmBody,
                deliveredDate: now,
                isTest: false,
                channelId: "9008",
                rule: MentionRule(),
                channelSeq: 1
            )
            #expect(dmNotif.priority == .dm, "Expected .dm for '\(dmTitle)' / '\(dmBody)'")
        }
    }

    @Test("Only a picture or sticker that is still missing is fetched for a message", arguments: [
        ("사진을 보냈습니다.", true), ("[사진] a.png", true), ("[스티커]", true),
        ("[파일] report.pdf", false), ("Grafana", false), ("확인했습니다", false),
    ])
    func onlyMissingPicturesAreFetched(body: String, fetched: Bool) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func message(seq: Int64? = 7, isTest: Bool = false, attachment: NotificationAttachment? = nil) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                title: "운영 현황", subtitle: nil, body: body, deliveredDate: now, isTest: isTest,
                channelId: "9001", attachment: attachment, rule: MentionRule(), explicitSender: "김개발",
                inferSenderFromBody: false, channelSeq: seq
            )
        }
        #expect(NotificationClassifier.shouldEnrich(message()) == fetched)
        // The picture is looked up by its sequence.
        #expect(!NotificationClassifier.shouldEnrich(message(seq: nil)))
        #expect(!NotificationClassifier.shouldEnrich(message(isTest: true)))
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        #expect(!NotificationClassifier.shouldEnrich(message(attachment: preview)))
    }

    @Test("Thread replies inside monitoring/alert rooms classify as .group/.mention unless bot-authored")
    func threadRepliesInsideAlertRoomClassifyAsHumanGroup() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let parentRoomAlert = NotificationClassifier.makeNotification(
            title: "Monitor Alerts",
            subtitle: nil,
            body: "CPU threshold exceeded",
            deliveredDate: now,
            isTest: false,
            channelId: "9100",
            rule: MentionRule(),
            channelSeq: 1
        )
        #expect(parentRoomAlert.priority == .bot)
        let identity = ThreadIdentity(channelId: "9101", parentChannelId: "9100", parentRoom: "Monitor Alerts", topic: "CPU check error")
        #expect(NotificationClassifier.classify(
            title: "Monitor Alerts | CPU check error", rawBody: "확인", parsedSender: nil, rule: MentionRule()
        ) == .bot)

        let threadHumanReply = NotificationClassifier.makeNotification(
            title: "Monitor Alerts | CPU check error",
            subtitle: nil,
            body: "RE: 정정된 메모리 읽기 에러 1건",
            deliveredDate: now,
            isTest: false,
            channelId: "9101",
            rule: MentionRule(),
            thread: identity,
            channelSeq: 1
        )
        #expect(threadHumanReply.priority == .group)

        let threadMentionReply = NotificationClassifier.makeNotification(
            title: "Monitor Alerts | CPU check error",
            subtitle: nil,
            body: "@김개발 확인 부탁드립니다",
            deliveredDate: now,
            isTest: false,
            channelId: "9101",
            rule: MentionRule(keywords: ["@김개발"]),
            thread: identity,
            channelSeq: 2
        )
        #expect(threadMentionReply.priority == .mention)

        let threadBotReply = NotificationClassifier.makeNotification(
            title: "Monitor Alerts | CPU check error",
            subtitle: nil,
            body: "GitHub Bot: failed",
            deliveredDate: now,
            isTest: false,
            channelId: "9101",
            rule: MentionRule(),
            thread: identity,
            channelSeq: 3
        )
        #expect(threadBotReply.priority == .bot)
    }

    @Test(arguments: [
        ("Dooray! Test | Review", "Dooray! Task" as String?, "Update posted", true, PriorityTier.bot),
        ("Dooray! Test | Review", nil, "GitHub Bot", true, .bot),
        ("Dooray! Test", "Alex", "Update posted", false, .bot),
        ("[TENANT] Dooray! News", nil, "Update posted", false, .bot),
        ("Weekly Updates", "Alex", "Update posted", false, .group),
    ])
    func threadTitleExceptionPreservesBotEvidence(
        title: String, sender: String?, body: String, isThread: Bool, expected: PriorityTier
    ) {
        #expect(NotificationClassifier.classify(
            title: title, rawBody: body, parsedSender: sender, rule: MentionRule(), isThread: isThread
        ) == expected)
    }

    @Test("Splits thread titles cleanly and preserves explicitSender with colons or brackets in body")
    func splitsThreadTitlesAndPreservesExplicitSender() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let split = ChannelTitleMatcher.splitThreadTitle("[팀] 서비스 배포 | repo 서버 반영 확인")
        #expect(split?.parentRoom == "[팀] 서비스 배포")
        #expect(split?.threadTopic == "repo 서버 반영 확인")
        #expect(ChannelTitleMatcher.splitThreadTitle("방제목 | ")?.threadTopic == "글타래")
        #expect(ChannelTitleMatcher.splitThreadTitle("일반 대화방") == nil)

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
        // Test notifications have no room, so their titles are compared.
        let test = DoorayNotification(title: "질문방", subtitle: nil, body: "f", deliveredDate: now, isTest: true)
        #expect(test.isSameConversation(as: DoorayNotification(title: "질문방", subtitle: nil, body: "g", deliveredDate: now, isTest: true)))
        #expect(!test.isSameConversation(as: DoorayNotification(title: "질문방 새이름", subtitle: nil, body: "g", deliveredDate: now, isTest: true)))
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

    @Test("Truncated 128 UTF-16 normal-room titles match full titles symmetrically without loosening sibling threads")
    func truncatedNormalRoomTitlesMatchSymmetrically() {
        let roomFull = String(repeating: "가", count: 140)
        let room128 = String(roomFull.prefix(128))
        #expect(room128.utf16.count == 128)

        #expect(ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: roomFull, targetTitle: room128))
        #expect(ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: room128, targetTitle: roomFull))
        #expect(ChannelTitleMatcher.matchesRoomOrParent(
            candidateTitle: "\(roomFull) | 스레드 주제",
            targetTitle: room128,
            thread: ThreadIdentity(channelId: "301", parentRoom: roomFull, topic: "스레드 주제")
        ))

        // Regression guard: sibling threads with short (< 10 char) topic must stay distinct.
        let siblingThread = ThreadIdentity(channelId: "302", parentRoom: roomFull, topic: "짧은주제")
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(
            candidateTitle: "\(roomFull) | 짧은주제",
            targetTitle: "\(roomFull) | 짧은주제 2",
            thread: siblingThread
        ))
    }
}
