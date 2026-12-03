import DoorayBoardCore
import DoorayBoardUI
import Foundation
import Testing

@Suite("DoorayBoardUI Presenter Baseline")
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

    @Test("Bot Ticker folds unpinned P3 bot cards only when non-bot or pinned cards exist")
    func botTickerRule() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let cal = Calendar(identifier: .gregorian)
        let presenter = BoardPresenter()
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
    }

    @Test("BannerPresenter maps notification and duration")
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
            channelId: "101"
        )
        let state = BannerPresenter().buildViewState(
            notification: notif,
            settings: SettingsSnapshot(toastDuration: 7.5)
        )
        #expect(state.title == "프로덕션 배포방")
        #expect(state.priority == .mention)
        #expect(state.displayDuration == 7.5)
    }
}
