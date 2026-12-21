import AppKit
import DoorayBoardCore
import DoorayBoardUI
import XCTest

@MainActor
final class Wave5ErgonomicsAndGlassUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func collectSubviews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        for sub in root.subviews {
            if let match = sub as? T {
                result.append(match)
            }
            result.append(contentsOf: collectSubviews(ofType: type, in: sub))
        }
        return result
    }

    func testBoardCardViewShimmerResumeAndTimeDiffGuard() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let msg = DoorayNotification(
            recId: 1,
            title: "릴리즈방",
            subtitle: nil,
            body: "김개발: 배포 준비 완료되었습니다.",
            sender: "김개발",
            cleanBody: "배포 준비 완료되었습니다.",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "ch-shimmer"
        )
        let card = ChannelCard(
            channelId: "ch-shimmer",
            title: "릴리즈방",
            messages: [msg],
            isPinned: false,
            isSummarizing: true
        )
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 220),
            card: card,
            isHighlighted: false,
            scale: .medium,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule(),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: false) },
            nowProvider: { now },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )

        XCTAssertTrue(cardView.hasActiveShimmerAnimationForTesting)
        cardView.setAnimationsPaused(true)
        XCTAssertFalse(cardView.hasActiveShimmerAnimationForTesting)
        cardView.setAnimationsPaused(false)
        XCTAssertTrue(cardView.hasActiveShimmerAnimationForTesting, "Resuming animations should restart shimmer when card.isSummarizing is true")
    }

    func testBannerMeasureHeightHonorsPrivacyModeAndProgressTrackIsInset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rich = DoorayNotification(
            recId: 2,
            title: "대외비방",
            subtitle: "긴 부제목 텍스트입니다",
            body: "이팀장: " + String(repeating: "아주 긴 본문 텍스트 내용입니다. ", count: 6),
            sender: "이팀장",
            cleanBody: String(repeating: "아주 긴 본문 텍스트 내용입니다. ", count: 6),
            priority: .mention,
            deliveredDate: now,
            isTest: false,
            channelId: "ch-priv",
            attachment: NotificationAttachment(
                title: "첨부 문서 제목",
                text: "첨부 본문 두 줄 이상 내용\n두 번째 줄 내용입니다",
                titleLink: "https://example.dooray.com/1",
                colorHex: "#ff0000"
            )
        )

        let fullPanel = BannerPanel(notification: rich, settings: SettingsSnapshot(displayMode: .banner))
        let privacyPanel = BannerPanel(notification: rich, settings: SettingsSnapshot(displayMode: .banner, privacyModeEnabled: true))
        defer {
            fullPanel.close()
            privacyPanel.close()
        }
        XCTAssertLessThan(privacyPanel.cardSize.height, fullPanel.cardSize.height, "Privacy mode banners should measure compact single-line height")

        var settings = SettingsSnapshot(displayMode: .banner)
        settings.toastDuration = 6.0
        let panel = BannerPanel(notification: rich, settings: settings)
        defer { panel.close() }
        if let root = panel.contentView {
            root.layoutSubtreeIfNeeded()
            let narrowTracks = collectSubviews(ofType: NSView.self, in: root).filter {
                $0.bounds.height >= 1.5 && $0.bounds.height <= 4.0 && $0.bounds.width > 100 && $0.layer?.cornerRadius ?? 0 > 0
            }
            XCTAssertFalse(narrowTracks.isEmpty, "Progress track should be horizontally inset with rounded corners")
        }
    }

    func testQuickControlPanelMovesUpdateToTopNoticeAndRendersPausedCatchUpSummary() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let release = AppReleaseInfo(
            tagName: "v1.12.0",
            version: "1.12.0",
            releasePageURL: URL(string: "https://github.com/ddangjin/dooray-board/releases/tag/v1.12.0")!,
            dmgDownloadURL: nil,
            dmgFilename: nil,
            sha256SumsURL: nil,
            releaseNotes: "Wave 5"
        )
        let recent = RecentNotificationMenuItem(
            id: UUID(),
            title: "최근방",
            sender: nil,
            snippet: "최근 메시지",
            priority: .group,
            deliveredDate: now,
            isCurrentlyVisible: false
        )
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.isPaused = true

        let state = QuickControlState(
            settings: settings,
            watcherStatus: .watching(appId: 1, lastRecId: 10),
            displays: [
                DisplayDescriptor(
                    displayId: 1,
                    name: "Main",
                    frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
                    visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
                    isPrimary: true
                ),
            ],
            resolvedDisplay: nil,
            targetDisplayName: "Main",
            highPriorityItems: [],
            recentItems: [recent],
            dismissedHistory: [],
            snoozedCards: [],
            recentTitles: [],
            visibleCount: 0,
            pausedArrivalCount: 4,
            pausedCatchUpSummary: "긴급대응방 2건 외 2개 대화방",
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .updateAvailable(release),
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let panel = QuickControlPanel(callbacks: QuickControlCallbacks())
        panel.show(anchoredTo: NSRect(x: -4000, y: -4000, width: 32, height: 24), state: state)
        defer { panel.dismiss() }

        let root = panel.contentView!
        let labels = collectSubviews(ofType: NSTextField.self, in: root).map(\.stringValue)
        XCTAssertTrue(labels.contains { $0.contains("긴급대응방 2건 외 2개 대화방") })

        let buttons = collectSubviews(ofType: PillActionButton.self, in: root)
        let updateButton = buttons.first(where: { $0.title.contains("1.12.0") || $0.title.contains("업데이트") })
        XCTAssertNotNil(updateButton, "Update CTA should exist as a top notice banner")
        if let updateBtn = updateButton, let settingsBtn = buttons.first(where: { $0.title.contains("세부 설정") }) {
            // In non-flipped AppKit coordinates, higher minY is visually higher (closer to top) than footer settingsBtn
            XCTAssertGreaterThan(updateBtn.convert(updateBtn.bounds, to: root).minY,
                                 settingsBtn.convert(settingsBtn.bounds, to: root).maxY)
        }
    }

    func testBoardHeaderCollapsesDisplayTitleUnder840pt() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let header = BoardHeaderView(boardWidth: 800, targetDisplayTitle: "LG UltraFine Display")
        header.frame = NSRect(x: 0, y: 0, width: 800, height: 48)
        header.update(
            cards: [],
            snoozedCards: [],
            watcherStatus: .watching(appId: 1, lastRecId: 1),
            undoTitle: nil,
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            targetDisplayTitle: "LG UltraFine Display",
            boardWidth: 800,
            now: now
        )
        let buttons = collectSubviews(ofType: PillActionButton.self, in: header)
        XCTAssertFalse(buttons.contains { $0.title == "LG UltraFine Display" },
                       "Display title should collapse to icon-only under 840pt width")
    }

    func testBoardStandbyShowsBothFilterResetAndWakeAllCTAsTogether() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let msg = DoorayNotification(
            recId: 10,
            title: "보류방",
            subtitle: nil,
            body: "보류 메시지",
            cleanBody: "보류 메시지",
            priority: .group,
            deliveredDate: now,
            isTest: false
        )
        let snoozed = SnoozedCard(card: ChannelCard(channelId: "snz-1", title: "보류방", messages: [msg]), wakeAt: now.addingTimeInterval(600))
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.filterMode = .humanOnly

        let standby = BoardStandbyView(
            watcherStatus: .watching(appId: 1, lastRecId: 1),
            snoozedCards: [snoozed],
            settings: settings,
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: now,
            calendar: .autoupdatingCurrent
        )
        standby.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        standby.layoutSubtreeIfNeeded()

        let ctaTitles = collectSubviews(ofType: PillActionButton.self, in: standby)
            .filter { !$0.isHidden }
            .map(\.title)
        XCTAssertTrue(ctaTitles.contains("필터 초기화"))
        XCTAssertTrue(ctaTitles.contains("보류 알림 모두 지금 보기"))
    }

    func testDedicatedBoardResponsiveColumnsAndUltrawideCap() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cards: [ChannelCard] = (0..<8).map { idx in
            let m = DoorayNotification(
                recId: Int64(idx + 1),
                title: "방-\(idx)",
                subtitle: nil,
                body: "본문 \(idx)",
                cleanBody: "본문 \(idx)",
                priority: .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(-idx)),
                isTest: false,
                channelId: "c-\(idx)"
            )
            return ChannelCard(channelId: "c-\(idx)", title: "방-\(idx)", messages: [m])
        }

        let panel960 = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 960, height: 720),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            mentionMatcher: MentionHighlighter()
        )
        panel960.update(
            snapshot: BoardSnapshot(cards: cards, watcherStatus: .watching(appId: 1, lastRecId: 8)),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        let rowYs960 = Set(panel960.cardViewsForTesting.prefix(3).map { Int(round($0.frame.minY)) })
        XCTAssertEqual(rowYs960.count, 2, "Expected 2 columns at 960pt (<1080pt) instead of 3 cramped columns")

        let panel1140 = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1140, height: 720),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            mentionMatcher: MentionHighlighter()
        )
        panel1140.update(
            snapshot: BoardSnapshot(cards: cards, watcherStatus: .watching(appId: 1, lastRecId: 8)),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        let rowYs1140 = Set(panel1140.cardViewsForTesting.prefix(3).map { Int(round($0.frame.minY)) })
        XCTAssertEqual(rowYs1140.count, 1, "Expected 3 columns at 1140pt (>=1080pt)")

        let ultra3 = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 3440, height: 1440),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            mentionMatcher: MentionHighlighter()
        )
        ultra3.update(
            snapshot: BoardSnapshot(cards: Array(cards.prefix(3)), watcherStatus: .watching(appId: 1, lastRecId: 3)),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        let totalCardsWidth = ultra3.cardViewsForTesting.reduce(CGFloat(0)) { max($0, $1.frame.maxX) }
            - (ultra3.cardViewsForTesting.map { $0.frame.minX }.min() ?? 0)
        XCTAssertLessThanOrEqual(totalCardsWidth, 2245, "Expected 3-card ultrawide grid width to cap near 2240pt")
    }

    func testAppKitBridgeContinuousCurveAndStatusIconWarningTint() {
        let surface = GlassSurfaceFactory.makeSurface(
            frame: NSRect(x: 0, y: 0, width: 200, height: 80),
            cornerRadius: 12,
            reduceTransparency: true
        )
        XCTAssertEqual(surface.container.layer?.cornerCurve, .continuous)

        let viewState = StatusIconPresenter.build(
            settings: SettingsSnapshot(),
            watcherStatus: .permissionDenied(rc: 23),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            now: Date(),
            calendar: .autoupdatingCurrent
        )
        XCTAssertEqual(viewState.badgeTint, .warning)
    }
}
