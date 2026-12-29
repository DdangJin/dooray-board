import AppKit
import DoorayBoardCore
import DoorayBoardUI
import XCTest

@MainActor
final class Wave4ErgonomicsAndUXUITests: XCTestCase {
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

    // 1. Expanded card scrolls to bottom, shows overflow header, ×N repeat pill, narrow mute collapse, attachment +N pill & host caption
    func testExpandedCardScrollToBottomOverflowRepeatNarrowMuteAndAttachmentHost() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var messages: [DoorayNotification] = []
        for idx in 0..<12 {
            messages.append(
                DoorayNotification(
                    title: "배포알림방",
                    subtitle: nil,
                    body: "김개발: 메시지 내용 \(idx) " + String(repeating: "긴 본문 텍스트 ", count: 5),
                    sender: "김개발",
                    cleanBody: "메시지 내용 \(idx) " + String(repeating: "긴 본문 텍스트 ", count: 5),
                    priority: idx == 0 ? .group : .bot,
                    deliveredDate: now.addingTimeInterval(TimeInterval(-idx * 60)),
                    isTest: false,
                    channelId: "ch-1",
                    attachment: idx == 0 ? NotificationAttachment(
                        title: "매우 긴 빌드 파이프라인 제목 텍스트가 길어서 잘리는 경우 테스트",
                        text: "배포 성공",
                        titleLink: "https://ci.example.dooray.com/job/42",
                        colorHex: "#00cc66",
                        extraCount: 2
                    ) : nil,
                    repeatCount: idx == 0 ? 3 : 1, channelSeq: Int64(200 - idx)
                )
            )
        }
        var card = ChannelCard(channelId: "ch-1", title: "배포알림방", messages: messages, isPinned: true)
        card.messageDisplayLimit = 8
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 280),
            card: card,
            isHighlighted: false,
            scale: .compact,
            isDense: false,
            isExpanded: true,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule(),
            motionInputProvider: { AccessibilityMotionInput() },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        cardView.layoutSubtreeIfNeeded()

        // Overflow header + ×N repeat badge + attachment +N pill + host caption
        let labels = collectSubviews(ofType: NSTextField.self, in: cardView).map(\.stringValue)
        XCTAssertTrue(labels.contains(where: { $0.contains("이전 메시지 4건 생략됨") }), "Labels: \(labels)")
        XCTAssertTrue(labels.contains(where: { $0 == "×3" }), "Expected ×3 repeat badge in \(labels)")
        XCTAssertTrue(labels.contains(where: { $0 == "+2" }), "Expected +2 trailing pill in \(labels)")
        XCTAssertTrue(labels.contains(where: { $0.contains("ci.example.dooray.com") }), "Expected host caption in \(labels)")

        // Narrow card (< 360) collapses mute button title to icon-only while keeping tooltip
        XCTAssertEqual(cardView.muteButtonTitleForTesting, "")
        XCTAssertTrue((cardView.muteButtonToolTipForTesting ?? "").contains("숨기"))

        // Expanded card message scroll view starts scrolled to the bottom (newest message)
        XCTAssertTrue(cardView.isMessageListScrolledToBottomForTesting)
    }

    // 2. Portrait narrow 1-column & Ultrawide centering + up-to-6 columns
    func testPortraitNarrowSingleColumnAndUltrawideResponsiveErgonomics() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)

        func makeCard(_ index: Int) -> ChannelCard {
            ChannelCard(
                channelId: "c-\(index)",
                title: "대화방 \(index)",
                messages: [
                    DoorayNotification(
                        title: "대화방 \(index)",
                        subtitle: nil,
                        body: "메시지 \(index)",
                        priority: .group,
                        deliveredDate: now.addingTimeInterval(TimeInterval(-index * 10)),
                        isTest: false,
                        channelId: "c-\(index)", channelSeq: Int64(index + 1)
                    ),
                ]
            )
        }

        // Portrait narrow 640x1200 with 5 cards -> 1 column (all cards have equal full canvas width)
        let portraitDisplay = DisplayDescriptor(
            displayId: 201,
            name: "Portrait",
            frame: DisplayRect(x: -5000, y: -5000, width: 640, height: 1200),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 640, height: 1175),
            isPrimary: false
        )
        let portraitPanel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 640, height: 1200),
            motionInputProvider: { AccessibilityMotionInput() },
            displaysProvider: { [portraitDisplay] },
            nowProvider: { now }
        )
        let fiveCards = (0..<5).map(makeCard)
        portraitPanel.update(
            snapshot: BoardSnapshot(cards: fiveCards, connectionStatus: .connected),
            settings: settings,
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        let portraitCardXs = Set(portraitPanel.cardViewsForTesting.map { Int(round($0.frame.minX)) })
        XCTAssertEqual(portraitCardXs.count, 1, "Portrait width < 700 with 5 cards must use 1 column")

        // Ultrawide 3440x1440 with 1 card centers canvas <= 1760pt; with 12 cards scales to >= 5 columns
        let ultrawideDisplay = DisplayDescriptor(
            displayId: 202,
            name: "Ultrawide",
            frame: DisplayRect(x: -5000, y: -5000, width: 3440, height: 1440),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 3440, height: 1415),
            isPrimary: false
        )
        let ultraPanel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 3440, height: 1440),
            motionInputProvider: { AccessibilityMotionInput() },
            displaysProvider: { [ultrawideDisplay] },
            nowProvider: { now }
        )
        ultraPanel.update(
            snapshot: BoardSnapshot(cards: [makeCard(0)], connectionStatus: .connected),
            settings: settings,
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        let singleCard = try XCTUnwrap(ultraPanel.cardViewsForTesting.first)
        XCTAssertLessThanOrEqual(singleCard.frame.width, 1760 + 1)

        let twelveCards = (0..<12).map(makeCard)
        settings.filterMode = .priorityAll
        ultraPanel.update(
            snapshot: BoardSnapshot(cards: twelveCards, connectionStatus: .connected),
            settings: settings,
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        let firstRowYs = Set(ultraPanel.cardViewsForTesting.prefix(5).map { Int(round($0.frame.minY)) })
        XCTAssertEqual(firstRowYs.count, 1, "Expected >= 5 columns on 3440pt ultrawide grid")
    }

    // 3. Privacy mode masking, header pause duration menu, standby filter reset CTA, VIP/copy context menu
    func testPrivacyModeHeaderPauseMenuStandbyResetFilterAndContextMenu() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard, privacyModeEnabled: true)
        let msg = DoorayNotification(
            title: "기밀프로젝트방",
            subtitle: "대외비 스레드",
            body: "김개발: 중요한 비밀번호 1234",
            sender: "김개발",
            cleanBody: "중요한 비밀번호 1234",
            priority: .mention,
            deliveredDate: now,
            isTest: false,
            channelId: "191",
            attachment: NotificationAttachment(
                title: "비밀 문서",
                text: "본문",
                titleLink: "https://docs.example.dooray.com/1",
                colorHex: "#ff0000"
            ), channelSeq: 10
        ).withUIRoomRuleAccount()
        let card = ChannelCard(
            channelId: "191",
            title: "기밀프로젝트방",
            messages: [msg],
            isPinned: false,
            summaryText: "핵심 비밀 요약",
            isVIP: false
        )

        // Privacy Mode on BoardCardView
        var vipToggled = false
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 240),
            card: card,
            isHighlighted: false,
            scale: .medium,
            privacyModeEnabled: true,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule(),
            motionInputProvider: { AccessibilityMotionInput() },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onToggleVIP: { vipToggled = $0 == uiRoomRuleTarget("191") },
            onOpenAttachmentLink: { _ in }
        )
        let cardText = collectSubviews(ofType: NSTextField.self, in: cardView).map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(cardText.contains("기밀프로젝트방"))
        XCTAssertTrue(cardText.contains("새 메시지 1건"))
        XCTAssertFalse(cardText.contains("1234"))
        XCTAssertFalse(cardText.contains("핵심 비밀 요약"))

        // Privacy Mode on BannerPanel
        let banner = BannerPanel(notification: msg, settings: settings)
        defer { banner.close() }
        if let root = banner.contentView {
            let bannerText = collectSubviews(ofType: NSTextField.self, in: root).map(\.stringValue).joined(separator: " ")
            XCTAssertTrue(bannerText.contains("기밀프로젝트방"))
            XCTAssertTrue(bannerText.contains("새 알림"))
            XCTAssertFalse(bannerText.contains("1234"))
        }

        // Context Menu on BoardCardView: VIP toggle, copy conversation, copy link, copy summary
        let menu = cardView.contextMenuForTesting()
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("VIP 지정"))
        XCTAssertTrue(titles.contains("전체 대화 복사"))
        XCTAssertTrue(titles.contains("첨부 링크 복사"))
        XCTAssertTrue(titles.contains("AI 요약 복사"))
        if let vipItem = menu.items.first(where: { $0.title == "VIP 지정" }), let target = vipItem.target, let action = vipItem.action {
            _ = target.perform(action, with: vipItem)
        }
        XCTAssertTrue(vipToggled)

        // HeaderView: Privacy toggle & Pause duration menu
        var privacyTapped = 0
        var pausedMinutes: [Int] = []
        let header = BoardHeaderView(boardWidth: 1280, targetDisplayTitle: "Main")
        header.onTogglePrivacyMode = { privacyTapped += 1 }
        header.onPauseDuration = { pausedMinutes.append($0) }
        header.update(
            cards: [card],
            snoozedCards: [],
            connectionStatus: .connected,
            undoTitle: nil,
            settings: settings,
            targetDisplayTitle: "Main",
            boardWidth: 1280,
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        _ = header.privacyButtonForTesting.accessibilityPerformPress()
        XCTAssertEqual(privacyTapped, 1)

        let pauseMenu = header.makePauseMenuForTesting()
        XCTAssertTrue(pauseMenu.items.contains(where: { $0.title.contains("30분") }))
        XCTAssertTrue(pauseMenu.items.contains(where: { $0.title.contains("1시간") }))
        XCTAssertTrue(pauseMenu.items.contains(where: { $0.title.contains("오늘") }))
        XCTAssertTrue(pauseMenu.items.contains(where: { $0.title.contains("수동") }))
        if let item = pauseMenu.items.first(where: { $0.title.contains("30분") }), let target = item.target, let action = item.action {
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(pausedMinutes, [30])

        // BoardStandbyView: Filter Reset CTA + fontScale + wrapping subtitle
        var resetCalled = 0
        settings.filterMode = .dmAndMentionOnly
        settings.fontScalePercent = 130
        let standby = BoardStandbyView(
            connectionStatus: .connected,
            snoozedCards: [],
            settings: settings,
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: now,
            calendar: Calendar(identifier: .gregorian),
            onResetFilterToAll: { resetCalled += 1 }
        )
        let standbyButtons = collectSubviews(ofType: PillActionButton.self, in: standby)
        let resetBtn = try XCTUnwrap(standbyButtons.first(where: { $0.title == "필터 초기화" }))
        _ = resetBtn.accessibilityPerformPress()
        XCTAssertEqual(resetCalled, 1)
        XCTAssertEqual(standby.subtitleMaximumNumberOfLinesForTesting, 2)
        XCTAssertGreaterThan(standby.clockFontSizeForTesting, 60)
    }

    // 4. Settings UX (minY clamp, unmuteAll confirmation, scroll views, VIP tab) & SF Symbol + Accessibility
    func testSettingsUXAndSFSymbolBadgesAndFullAccessibility() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )

        // Screen clamping prevents minY from dropping below visibleFrame.minY
        let clamped = SettingsWindowController.clampedTabFrame(
            currentFrame: NSRect(x: 100, y: 80, width: 580, height: 340),
            targetSize: NSSize(width: 580, height: 640),
            visibleFrame: NSRect(x: 0, y: 40, width: 1280, height: 760)
        )
        XCTAssertGreaterThanOrEqual(clamped.minY, 40)
        XCTAssertLessThanOrEqual(clamped.maxY, 800)

        var unmuteAllCount = 0
        var confirmationCount = 0
        var removedVIP: [RoomRuleTarget] = []
        var callbacks = SettingsWindowCallbacks()
        callbacks.currentRoomRuleAccount = { uiRoomRuleAccount }
        callbacks.onUnmuteAllRooms = { _ in unmuteAllCount += 1 }
        callbacks.onRemoveVIPRoom = { removedVIP.append($0) }

        var state = QuickControlState(
            settings: SettingsSnapshot(
                hiddenChannelIds: [uiRoomRuleKey("2")],
                vipChannelIds: [uiRoomRuleKey("3")]
            ),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: "Main",
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [
                .init(key: uiRoomRuleKey("1"), title: "최근방"),
                .init(key: uiRoomRuleKey("2"), title: "숨김방"),
                .init(key: uiRoomRuleKey("3"), title: "중요VIP방")
            ],
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: false,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )
        state.currentRoomRuleAccount = uiRoomRuleAccount
        let controller = SettingsWindowController(
            state: state,
            callbacks: callbacks,
            confirmUnmuteAll: {
                confirmationCount += 1
                return false
            }
        )
        defer { controller.close() }

        // Display & System tabs are wrapped in NSScrollView
        let tab1 = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 1).view)
        let tab3 = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 3).view)
        XCTAssertFalse(collectSubviews(ofType: NSScrollView.self, in: tab1).isEmpty)
        XCTAssertFalse(collectSubviews(ofType: NSScrollView.self, in: tab3).isEmpty)

        // Declining unmuteAll confirmation does NOT fire onUnmuteAllRooms
        controller.triggerUnmuteAllForTesting()
        XCTAssertEqual(confirmationCount, 1)
        XCTAssertEqual(unmuteAllCount, 0)

        // VIP Room remove in tab 2 works
        let tab2 = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 2).view)
        let tab2Buttons = collectSubviews(ofType: NSButton.self, in: tab2)
        let vipRemoveBtn = try XCTUnwrap(tab2Buttons.first(where: { $0.title == "VIP 해제" }))
        vipRemoveBtn.performClick(nil)
        XCTAssertEqual(removedVIP, [uiRoomRuleTarget("3")])

        // Accessibility: Reduce Transparency = true produces 1.0 alpha on backdrop & ticker
        let opaqueBackdrop = BoardColors.backdrop(opacity: .translucent, reduceTransparency: true)
        XCTAssertEqual(opaqueBackdrop.alphaComponent, 1.0, accuracy: 0.001)

        let botMsg = DoorayNotification(title: "Jenkins", subtitle: nil, body: "성공", priority: .bot, deliveredDate: now, isTest: false, channelId: "b1", channelSeq: 1)
        let ticker = BotTickerBarView(
            frame: NSRect(x: 0, y: 0, width: 600, height: 38),
            botCards: [ChannelCard(channelId: "b1", title: "Jenkins", messages: [botMsg])],
            fontMultiplier: 1.0,
            motionInput: AccessibilityMotionInput(increaseContrast: true, reduceTransparency: true),
            onActivate: { _ in },
            onDismissAll: {}
        )
        XCTAssertEqual(ticker.layer?.backgroundColor?.alpha ?? 0, 1.0, accuracy: 0.001)

        // Reduce Motion disables BannerPanel GPU progress CABasicAnimation while keeping track visible
        let motionBanner = BannerPanel(
            notification: botMsg,
            settings: SettingsSnapshot(displayMode: .banner, toastDuration: 6.0),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { motionBanner.close() }
        motionBanner.scheduleDismiss(after: 6.0)
        XCTAssertTrue(motionBanner.isProgressBarVisibleForTesting)
        XCTAssertFalse(motionBanner.hasGPUProgressAnimationForTesting)

        // SF Symbol badge polish: no emoji prefix on summary badge ("AI 요약", not "✨ AI 요약")
        var sumCard = ChannelCard(channelId: "s1", title: "개발팀", messages: [botMsg], isPinned: true, isVIP: true)
        sumCard.summaryText = "요약 텍스트"
        let sumView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 220),
            card: sumCard,
            isHighlighted: false,
            scale: .medium,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule(),
            motionInputProvider: { AccessibilityMotionInput(increaseContrast: true) },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        XCTAssertEqual(sumView.summaryBadgeTextForTesting, "AI 요약")
        XCTAssertFalse((sumView.pinBadgeTextForTesting ?? "").contains("📌"))
        XCTAssertGreaterThanOrEqual(sumView.secondaryLabelAlphaForTesting, 0.85)
    }
}
