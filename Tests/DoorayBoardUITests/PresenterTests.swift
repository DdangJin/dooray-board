import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation
import Testing

@Suite("DoorayBoardUI Presenter & DesignTokens")
struct PresenterTests {
    @Test("BoardHeaderViewState formats natural Korean counters")
    func koreanCounters() {
        let header = BoardHeaderViewState(
            roomCount: 2,
            highPriorityCount: 1,
            boardWidth: 1440,
            watcherStatus: .watching(appId: 1, lastRecId: 10),
            pauseStatusText: nil,
            undoTitle: nil,
            snoozedCount: 0,
            isFilterActive: false
        )
        #expect(header.roomCountText == "대화방 2개")
        #expect(header.highPriorityText == "중요 1건")
        #expect(header.compactness == .full)
        #expect(!header.isUltraNarrow)
    }

    @Test(
        "Header layout compactness adapts across desktop, narrow, and portrait widths",
        arguments: [
            (1280.0, HeaderLayoutCompactness.full, false),
            (1120.0, HeaderLayoutCompactness.compact, false),
            (960.0, HeaderLayoutCompactness.narrow, false),
            (720.0, HeaderLayoutCompactness.portrait, true),
        ]
    )
    func widthBreakpoints(width: Double, expected: HeaderLayoutCompactness, ultraNarrow: Bool) {
        let header = BoardHeaderViewState(
            roomCount: 1,
            highPriorityCount: 0,
            boardWidth: width,
            watcherStatus: .initializing,
            pauseStatusText: nil,
            undoTitle: nil,
            snoozedCount: 0,
            isFilterActive: false
        )
        #expect(header.compactness == expected)
        #expect(header.isUltraNarrow == ultraNarrow)
    }

    @Test("DefaultBoardPresenter folds unpinned P3 bot cards only when non-bot or pinned cards exist")
    func botTickerRule() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let cal = Calendar(identifier: .gregorian)
        let presenter = DefaultBoardPresenter()
        let settings = SettingsSnapshot()
        let botMsg = DoorayNotification(
            recId: 1,
            title: "GitHub Actions",
            subtitle: nil,
            body: "passed",
            priority: .bot,
            deliveredDate: now,
            isTest: false,
            channelId: "1"
        )
        let dmMsg = DoorayNotification(
            recId: 2,
            title: "이디자인",
            subtitle: nil,
            body: "DM",
            priority: .dm,
            deliveredDate: now,
            isTest: false,
            channelId: "2"
        )

        let botOnly = BoardSnapshot(cards: [ChannelCard(channelId: "1", title: "GitHub Actions", messages: [botMsg])])
        let botOnlyState = presenter.buildViewState(
            snapshot: botOnly,
            settings: settings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )
        #expect(botOnlyState.mainCards.count == 1)
        #expect(botOnlyState.botTicker == nil)

        let pinnedBotAndOtherBot = BoardSnapshot(cards: [
            ChannelCard(channelId: "1", title: "GitHub Actions", messages: [botMsg], isPinned: true),
            ChannelCard(channelId: "3", title: "Jenkins", messages: [DoorayNotification(recId: 3, title: "Jenkins", subtitle: nil, body: "ok", priority: .bot, deliveredDate: now, isTest: false, channelId: "3")]),
        ])
        let pinnedBotState = presenter.buildViewState(
            snapshot: pinnedBotAndOtherBot,
            settings: settings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )
        #expect(pinnedBotState.mainCards.count == 1)
        #expect(pinnedBotState.mainCards.first?.isPinned == true)
        #expect(pinnedBotState.botTicker?.badgeText == "BOT 1건")

        let mixed = BoardSnapshot(cards: [
            ChannelCard(channelId: "2", title: "이디자인", messages: [dmMsg]),
            ChannelCard(channelId: "1", title: "GitHub Actions", messages: [botMsg]),
        ])
        let mixedState = presenter.buildViewState(
            snapshot: mixed,
            settings: settings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )
        #expect(mixedState.mainCards.count == 1)
        #expect(mixedState.botTicker?.badgeText == "BOT 1건")

        // Multi-message bot card sums unreadCount in BotTickerViewState.badgeText
        let secondBotMsg = DoorayNotification(
            recId: 4,
            title: "GitHub Actions",
            subtitle: nil,
            body: "deploy ok",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(1),
            isTest: false,
            channelId: "1"
        )
        let multiBotSnapshot = BoardSnapshot(cards: [
            ChannelCard(channelId: "2", title: "이디자인", messages: [dmMsg]),
            ChannelCard(channelId: "1", title: "GitHub Actions", messages: [secondBotMsg, botMsg]),
        ])
        let multiBotState = presenter.buildViewState(
            snapshot: multiBotSnapshot,
            settings: settings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )
        #expect(multiBotState.botTicker?.badgeText == "BOT 2건")
    }

    @Test("DefaultBoardPresenter computes relative time, visual decay alpha, and standby summary")
    func relativeTimeVisualDecayAndSummary() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let presenter = DefaultBoardPresenter()
        let settings = SettingsSnapshot()

        let fresh = DoorayNotification(recId: 1, title: "일반방1", subtitle: nil, body: "recent", priority: .group, deliveredDate: now.addingTimeInterval(-120), isTest: false, channelId: "10")
        let aging = DoorayNotification(recId: 2, title: "일반방2", subtitle: nil, body: "30m", priority: .group, deliveredDate: now.addingTimeInterval(-1800), isTest: false, channelId: "11")
        let stale = DoorayNotification(recId: 3, title: "일반방3", subtitle: nil, body: "2h", priority: .group, deliveredDate: now.addingTimeInterval(-7200), isTest: false, channelId: "12")
        let staleMention = DoorayNotification(recId: 4, title: "배포방", subtitle: nil, body: "@김개발", priority: .mention, deliveredDate: now.addingTimeInterval(-7200), isTest: false, channelId: "13")
        let stalePinned = DoorayNotification(recId: 5, title: "고정방", subtitle: nil, body: "pinned", priority: .group, deliveredDate: now.addingTimeInterval(-7200), isTest: false, channelId: "14")

        let snapshot = BoardSnapshot(
            cards: [
                ChannelCard(channelId: "14", title: "고정방", messages: [stalePinned], isPinned: true),
                ChannelCard(channelId: "13", title: "배포방", messages: [staleMention]),
                ChannelCard(channelId: "10", title: "일반방1", messages: [fresh]),
                ChannelCard(channelId: "11", title: "일반방2", messages: [aging]),
                ChannelCard(channelId: "12", title: "일반방3", messages: [stale]),
            ],
            dailyHandledCount: 7,
            lastHandledAt: now.addingTimeInterval(-300)
        )

        let normalState = presenter.buildViewState(
            snapshot: snapshot,
            settings: settings,
            boardWidth: 1280,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )
        #expect(normalState.header.roomCountText == "대화방 5개")
        #expect(normalState.header.highPriorityText == "중요 1건")
        #expect(normalState.mainCards[0].visualDecayAlpha == 1.0)
        #expect(normalState.mainCards[1].visualDecayAlpha == 1.0)
        #expect(normalState.mainCards[2].relativeTimeText == "2분 전")
        #expect(normalState.mainCards[2].visualDecayAlpha == 1.0)
        #expect(normalState.mainCards[3].relativeTimeText == "30분 전")
        #expect(normalState.mainCards[3].visualDecayAlpha == 0.84)
        #expect(normalState.mainCards[4].relativeTimeText == "2시간 전")
        #expect(normalState.mainCards[4].visualDecayAlpha == 0.68)
        #expect(normalState.standbyDailySummary?.contains("오늘 확인한 알림 7건") == true)
        #expect(normalState.standbyDailySummary?.contains("마지막") == true)

        let contrastState = presenter.buildViewState(
            snapshot: snapshot,
            settings: settings,
            boardWidth: 1280,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput(increaseContrast: true)
        )
        #expect(contrastState.mainCards.allSatisfy { $0.visualDecayAlpha == 1.0 })
    }

    @Test("OLED pixel shift stays within 12pt and zeros under Reduce Motion or Low Power Mode")
    func oledPixelShiftAndMotionPolicy() {
        let cal = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let presenter = DefaultBoardPresenter()
        let dimSettings = SettingsSnapshot(dimStandbyMode: true)
        let empty = BoardSnapshot(cards: [])

        let stateA = presenter.buildViewState(
            snapshot: empty,
            settings: dimSettings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )
        let stateB = presenter.buildViewState(
            snapshot: empty,
            settings: dimSettings,
            boardWidth: 1440,
            now: now.addingTimeInterval(60),
            calendar: cal,
            motionInput: AccessibilityMotionInput()
        )

        #expect(stateA.isStandby)
        #expect(stateA.isDimStandby)
        #expect(abs(stateA.pixelShiftOffset.x) <= 12.0)
        #expect(abs(stateA.pixelShiftOffset.y) <= 12.0)
        #expect(hypot(stateA.pixelShiftOffset.x, stateA.pixelShiftOffset.y) <= 12.0)
        #expect(stateA.pixelShiftOffset != stateB.pixelShiftOffset)

        let reducedState = presenter.buildViewState(
            snapshot: empty,
            settings: dimSettings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput(reduceMotion: true)
        )
        #expect(reducedState.pixelShiftOffset == DisplayPoint(x: 0, y: 0))

        let lowPowerState = presenter.buildViewState(
            snapshot: empty,
            settings: dimSettings,
            boardWidth: 1440,
            now: now,
            calendar: cal,
            motionInput: AccessibilityMotionInput(lowPowerMode: true)
        )
        #expect(lowPowerState.pixelShiftOffset == DisplayPoint(x: 0, y: 0))
    }

    @Test("DefaultBannerPresenter maps notification, sender, attachment summary, and duration")
    func bannerPresenterMapping() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let notif = DoorayNotification(
            recId: 10,
            title: "프로덕션 배포방",
            subtitle: nil,
            body: "@김개발 확인 부탁",
            sender: "박리드",
            cleanBody: "@김개발 확인 부탁",
            priority: .mention,
            deliveredDate: now,
            isTest: true,
            channelId: "101",
            attachment: NotificationAttachment(title: "릴리즈 체크리스트", text: nil, titleLink: nil, colorHex: nil)
        )
        let state = DefaultBannerPresenter().buildViewState(
            notification: notif,
            settings: SettingsSnapshot(toastDuration: 7.5)
        )
        #expect(state.notificationId == notif.id)
        #expect(state.title == "프로덕션 배포방")
        #expect(state.sender == "박리드")
        #expect(state.priority == .mention)
        #expect(state.displayDuration == 7.5)
        #expect(state.accessibilityLabel.contains("프로덕션 배포방"))
        #expect(state.accessibilityLabel.contains("릴리즈 체크리스트"))
    }

    @Test("MentionAttributedTextBuilder highlights rule matches and respects token boundaries")
    @MainActor
    func mentionAttributedTextBuilderHighlights() {
        let builder = MentionAttributedTextBuilder(
            matcher: DefaultMentionRangeMatcher(),
            rule: MentionRule(keywords: ["김개발", "OPS OPS", "@dev"], includeChannelMention: true)
        )
        let baseFont = NSFont.systemFont(ofSize: 14, weight: .regular)
        let baseColor = NSColor.white

        let emailAttr = builder.attributedString(text: "contact dev@all.com please", baseFont: baseFont, baseColor: baseColor)
        let emailRange = (emailAttr.string as NSString).range(of: "@all")
        let emailBg = emailAttr.attribute(.backgroundColor, at: emailRange.location, effectiveRange: nil)
        #expect(emailBg == nil)

        let mentionAttr = builder.attributedString(text: "@All 그리고 김개발 확인", baseFont: baseFont, baseColor: baseColor)
        let allRange = (mentionAttr.string as NSString).range(of: "@All")
        let kwRange = (mentionAttr.string as NSString).range(of: "김개발")
        #expect(mentionAttr.attribute(.backgroundColor, at: allRange.location, effectiveRange: nil) != nil)
        #expect(mentionAttr.attribute(.backgroundColor, at: kwRange.location, effectiveRange: nil) != nil)

        let text = "🧪 xOPS ops OPS!"
        let overlap = builder.attributedString(text: text, baseFont: baseFont, baseColor: baseColor)
        let expected = (text as NSString).range(of: "ops OPS")
        var highlightRange = NSRange()
        #expect(overlap.string == text)
        #expect(overlap.attribute(.backgroundColor, at: expected.location, effectiveRange: &highlightRange) != nil)
        #expect(highlightRange == expected)

        for rejected in ["xOPS OPS", "@developer"] {
            let attr = builder.attributedString(text: rejected, baseFont: baseFont, baseColor: baseColor)
            for index in 0..<attr.length {
                #expect(attr.attribute(.backgroundColor, at: index, effectiveRange: nil) == nil)
            }
        }
    }

    @Test("CardScale metrics scale with the font multiplier and dense mode")
    func cardScaleSizingMetrics() {
        #expect(CardScale.hero.titleFontSize(multiplier: 1.0) == 30)
        #expect(CardScale.large.titleFontSize(multiplier: 1.0) == 21)
        #expect(CardScale.medium.bodyFontSize(multiplier: 1.0) == 15)
        #expect(CardScale.compact.bodyFontSize(multiplier: 1.0, isDense: true) == 13)
        #expect(CardScale.hero.padding == 28)
        #expect(CardScale.compact.padding == 14)
    }

    @Test("BoardFormatters honor explicit calendar TimeZone across UTC/KST/PST boundaries")
    func boardFormattersHonorCalendarTimeZone() {
        // 2026-12-06 16:30:00 UTC -> 2026-12-07 01:30 KST / 2026-12-06 08:30 PST
        let instant = Date(timeIntervalSince1970: 1_796_574_600)
        var kstCal = Calendar(identifier: .gregorian)
        kstCal.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        var pstCal = Calendar(identifier: .gregorian)
        pstCal.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!

        #expect(BoardFormatters.formatFullDateTime(instant, calendar: kstCal) == "2026-12-07 01:30:00")
        #expect(BoardFormatters.formatFullDateTime(instant, calendar: pstCal) == "2026-12-06 08:30:00")
        #expect(BoardFormatters.formatKoreanDate(instant, calendar: kstCal).hasPrefix("12월 7일"))
        #expect(BoardFormatters.formatKoreanDate(instant, calendar: pstCal).hasPrefix("12월 6일"))
    }

    @Test("DefaultBoardPresenter.cardAccessibilitySummary includes pinned state and AI summary")
    func cardAccessibilitySummaryIncludesPinAndSummary() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let msg = DoorayNotification(
            recId: 77,
            title: "플랫폼팀",
            subtitle: nil,
            body: "이디자인: 배포 진행할까요?",
            sender: "이디자인",
            cleanBody: "배포 진행할까요?",
            priority: .mention,
            deliveredDate: now,
            isTest: false,
            channelId: "ch-77"
        )
        let card = ChannelCard(
            channelId: "ch-77",
            title: "플랫폼팀",
            messages: [msg],
            isPinned: true,
            summaryText: "배포 승인 요청"
        )
        let summary = DefaultBoardPresenter.cardAccessibilitySummary(for: card)
        #expect(summary.contains("고정됨"))
        #expect(summary.contains("요약: 배포 승인 요청"))
    }
}
