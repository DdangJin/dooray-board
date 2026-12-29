import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class FontScaleLayoutUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private static let percents = [FontScale.minPercent, FontScale.defaultPercent, FontScale.maxPercent]

    private func sampleCards(now: Date) -> [ChannelCard] {
        let identity = ThreadIdentity(channelId: "301", parentRoom: "질문방", topic: "배포 일정 관련 글타래 제목이 길게 이어지는 경우")
        let threadTitle = "\(identity.parentRoom) | \(identity.topic)"
        let thread = ChannelCard(
            channelId: "301",
            title: threadTitle,
            messages: [
                DoorayNotification(title: threadTitle, subtitle: nil, body: "김개발: 최신 답글", sender: "김개발", cleanBody: "최신 답글이 여러 줄로 길게 이어집니다. 확인 부탁드립니다. 오늘 오후까지 반영 예정입니다.", priority: .mention, deliveredDate: now, isTest: false, channelId: "301", thread: identity, channelSeq: 3),
                DoorayNotification(title: threadTitle, subtitle: nil, body: "박리드: 이전 답글", sender: "박리드", cleanBody: "이전 답글", priority: .group, deliveredDate: now.addingTimeInterval(-60), isTest: false, channelId: "301", thread: identity, channelSeq: 2),
            ],
            isPinned: true,
            summaryText: "배포 일정 확인 요청"
        )
        let attachment = NotificationAttachment(title: "빌드 결과 문서", text: "첫 줄 설명\n둘째 줄 설명", titleLink: "https://example.dooray.com/1", colorHex: "#ff9f0a")
        let dm = ChannelCard(
            channelId: "302",
            title: "이디자인",
            messages: [
                DoorayNotification(title: "이디자인", subtitle: nil, body: "이디자인: 시안 공유", sender: "이디자인", cleanBody: "시안 공유드립니다", priority: .dm, deliveredDate: now, isTest: false, channelId: "302", attachment: attachment, channelSeq: 4),
            ]
        )
        let bot = ChannelCard(
            channelId: "303",
            title: "[CI] 빌드 알림",
            messages: [
                DoorayNotification(title: "[CI] 빌드 알림", subtitle: nil, body: "빌드 성공", cleanBody: "빌드 성공", priority: .bot, deliveredDate: now, isTest: false, channelId: "303", channelSeq: 5),
            ]
        )
        return [thread, dm, bot]
    }

    func testNarrowCardWithoutVisibleBadgesKeepsItsTitleAtTheTop() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        var card = ChannelCard(
            channelId: "304",
            title: "운영 알림 공유방",
            messages: [
                DoorayNotification(title: "운영 알림 공유방", subtitle: nil, body: "김개발: 확인 부탁드립니다", sender: "김개발", cleanBody: "확인 부탁드립니다", priority: .group, deliveredDate: now, isTest: false, channelId: "304", channelSeq: 6),
            ]
        )
        func makeView(width: CGFloat) -> BoardCardView {
            BoardCardView(
                frame: NSRect(x: 0, y: 0, width: width, height: 420), card: card, isHighlighted: false, scale: .large, fontMultiplier: 1.6,
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }, nowProvider: { now },
                onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {}, onOpenAttachmentLink: { _ in }
            )
        }
        let wide = makeView(width: 900)
        XCTAssertFalse(wide.isTopRowStackedForTesting)
        let titleHeight = try XCTUnwrap(wide.mainStackRowFramesForTesting.first).height

        let view = makeView(width: 458)
        XCTAssertTrue(view.isTopRowStackedForTesting, "The card must be narrow enough to put badges on their own line")
        // Views outside a window never report ambiguous layout.
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(view)
        let states: [(name: String, pinned: Bool, vip: Bool)] = [
            ("initial", false, false), ("pinned", true, false), ("unpinned", false, false),
            ("VIP", false, true), ("pinned VIP", true, true), ("cleared", false, false),
        ]
        for state in states {
            card.isPinned = state.pinned
            card.isVIP = state.vip
            view.configure(
                frame: view.frame, card: card, isHighlighted: false, scale: .large, isDense: false, isExpanded: false, fontMultiplier: 1.6,
                useDeepLinkOnCardClick: true, mentionMatcher: DefaultMentionRangeMatcher(), mentionRule: MentionRule()
            )
            let topRow = try XCTUnwrap(view.mainStackRowFramesForTesting.first)
            let mainStack = try XCTUnwrap(view.foregroundContainerForTesting?.subviews.compactMap { $0 as? NSStackView }.first { $0.orientation == .vertical })
            XCTAssertFalse(mainStack.hasAmbiguousLayout, state.name)
            if state.pinned || state.vip {
                XCTAssertGreaterThan(topRow.height, titleHeight + 10, "\(state.name): the badge line sits above the title")
                XCTAssertLessThan(topRow.height, titleHeight * 2, state.name)
            } else {
                XCTAssertEqual(topRow.height, titleHeight, accuracy: 0.5, "\(state.name): no empty badge line above the title")
            }
            XCTAssertEqual(view.layoutIssuesForTesting, [], state.name)
        }
        XCTAssertEqual(view.contentRebuildCountForTesting, 0, "Badges toggle in place")
    }

    func testBoardCardsHeaderAndTickerLayOutWithoutClippingAcrossFontScaleRange() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let snapshot = BoardSnapshot(cards: sampleCards(now: now))
        for width in [BoardWindowGeometry.minimumWidth, 1280.0, 1920.0] {
            let board = DedicatedBoardPanel(
                frame: NSRect(x: -5000, y: -5000, width: width, height: 800),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
                nowProvider: { now }
            )
            defer { board.close() }
            var previousSize: CGFloat = 0
            for percent in Self.percents {
                let settings = SettingsSnapshot(fontScalePercent: percent)
                board.update(snapshot: snapshot, settings: settings)
                board.contentView?.layoutSubtreeIfNeeded()

                XCTAssertEqual(board.cardViewsForTesting.count, 2)
                for card in board.cardViewsForTesting {
                    XCTAssertEqual(card.layoutIssuesForTesting, [], "card \(card.displayedTitleTextForTesting ?? "") at \(percent)% / \(Int(width))pt")
                }
                XCTAssertEqual(board.botTickerLayoutIssuesForTesting, [], "bot ticker at \(percent)% / \(Int(width))pt")
                XCTAssertLessThanOrEqual(board.headerLeftFrameForTesting.maxX, board.headerRightFrameForTesting.minX + 0.5, "header at \(percent)%")

                let fields = board.cardViewsForTesting.flatMap { collectSubviews(ofType: NSTextField.self, in: $0) }
                let latest = try XCTUnwrap(fields.first { $0.stringValue.contains("최신 답글") })
                let earlier = try XCTUnwrap(fields.first { $0.stringValue.contains("이전 답글") })
                let size = bodyFontSize(latest)
                XCTAssertGreaterThan(size, previousSize, "live scale change did not resize the reply at \(percent)% / \(width)pt")
                previousSize = size
                XCTAssertLessThanOrEqual(bodyFontSize(earlier), size, "older reply outgrows the latest at \(percent)%")
            }
        }
    }

    func testStandbyClockFitsSmallestBoardWindowAcrossFontScaleRange() {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        for percent in Self.percents {
            let settings = SettingsSnapshot(fontScalePercent: percent)
            let board = DedicatedBoardPanel(
                frame: NSRect(x: -5000, y: -5000, width: BoardWindowGeometry.minimumWidth, height: BoardWindowGeometry.minimumHeight),
                settings: settings,
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
                nowProvider: { now }
            )
            defer { board.close() }
            board.update(snapshot: BoardSnapshot(cards: [], dailyHandledCount: 4, lastHandledAt: now), settings: settings)
            let standby = board.standbyViewForTesting
            XCTAssertEqual(standby?.clockFontSizeForTesting, round(56 * CGFloat(percent) / 100))
            XCTAssertEqual(standby?.layoutIssuesForTesting, [], "standby at \(percent)%")
        }
    }

    private func ownBitmap(of view: NSView) -> CGImage? {
        let contents = view.layer?.contents.map { $0 as CFTypeRef }
        return contents.flatMap { CFGetTypeID($0) == CGImage.typeID ? ($0 as! CGImage) : nil }
    }

    private func textFields(in root: NSView) -> [NSTextField] {
        root.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? textFields(in: $0) }
    }

    func testLongCardTextSuppliesItsOwnBitmapAndRedrawsOnlyWhenChanged() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let id = UUID()
        func card(_ body: String, summary: String) -> ChannelCard {
            let attachment = NotificationAttachment(title: "빌드 결과 문서", text: "첫 줄 설명\n둘째 줄 설명", titleLink: "https://example.dooray.com/1", colorHex: nil)
            let message = DoorayNotification(
                id: id, title: "디자인팀", subtitle: nil, body: body, sender: "이디자인", cleanBody: body,
                priority: .dm, deliveredDate: now, isTest: false, channelId: "302", attachment: attachment, channelSeq: 1
            )
            return ChannelCard(channelId: "302", title: "디자인팀", messages: [message], summaryText: summary)
        }
        let long = String(repeating: "내일 오전 배포 일정 확인 부탁드립니다 ", count: 8)
        let host = NSPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 460, height: 900),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let view = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 900), card: card(long, summary: "배포 일정 확인 요청"),
            isHighlighted: false, scale: .large, fontMultiplier: 1.6,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }, nowProvider: { now },
            onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {}, onOpenAttachmentLink: { _ in }
        )
        host.contentView = view
        host.orderFrontRegardless()

        func bitmaps(_ texts: [String]) throws -> [CGImage] {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            CATransaction.flush()
            let fields = try texts.map { text in
                try XCTUnwrap(textFields(in: view).first { $0.stringValue.contains(text) }, text)
            }
            let deadline = Date().addingTimeInterval(30)
            while fields.contains(where: { ownBitmap(of: $0) == nil }) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            return try zip(texts, fields).map { text, field in
                let image = try XCTUnwrap(ownBitmap(of: field), "Core Animation draws \(text)")
                XCTAssertEqual(CGFloat(image.width), (field.bounds.width * host.backingScaleFactor).rounded(.up), text)
                XCTAssertGreaterThanOrEqual(CGFloat(image.height), (field.bounds.height * host.backingScaleFactor).rounded(.up), text)
                return image
            }
        }

        let texts = ["디자인팀", "내일 오전", "배포 일정 확인 요청", "빌드 결과", "첫 줄"]
        let first = try bitmaps(texts)
        XCTAssertTrue(try zip(bitmaps(texts), first).allSatisfy { $0 === $1 }, "unchanged text must not redraw")

        view.configure(
            frame: view.frame, card: card("변경 " + long, summary: "회의 일정 변경"), isHighlighted: false, scale: .large,
            isDense: false, isExpanded: false, fontMultiplier: 1.6, useDeepLinkOnCardClick: true,
            mentionMatcher: DefaultMentionRangeMatcher(), mentionRule: MentionRule()
        )
        XCTAssertFalse(try bitmaps(["변경 내일 오전"])[0] === first[1])
        _ = try bitmaps(["회의 일정 변경"])
    }

    func testSqueezedCardTextStillShowsItsFirstLine() throws {
        let text = NSAttributedString(
            string: String(repeating: "내일 오전 배포 일정 확인 부탁드립니다 ", count: 4),
            attributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.white]
        )
        let window = NSPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 120),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func ink(_ field: NSTextField, height: CGFloat) throws -> [CGFloat] {
            field.attributedStringValue = text
            field.isSelectable = false
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 2
            field.frame = NSRect(x: 0, y: 80 - height, width: 300, height: height)
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
            host.addSubview(field)
            window.contentView = host
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            CATransaction.flush()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return (0..<bitmap.pixelsHigh).flatMap { y in
                (0..<bitmap.pixelsWide).map { bitmap.colorAt(x: $0, y: y)?.alphaComponent ?? 0 }
            }
        }

        for height: CGFloat in [6, 16, 28, 56] {
            let expected = try ink(NSTextField(wrappingLabelWithString: ""), height: height)
            let actual = try ink(BitmapTextField(wrappingLabelWithString: ""), height: height)
            let difference = zip(actual, expected).reduce(0) { $0 + abs($1.0 - $1.1) }
            XCTAssertGreaterThan(expected.reduce(0, +), 1_000)
            XCTAssertLessThan(difference / expected.reduce(0, +), 0.15, "height \(height)")
        }
    }

    func testAttachmentTitleStaysInsideItsBox() throws {
        let attachment = NotificationAttachment(title: "빌드 결과 문서", text: "설명", titleLink: "https://example.dooray.com/1", colorHex: nil)
        let message = DoorayNotification(
            title: "디자인팀", subtitle: nil, body: "확인", sender: "이디자인", cleanBody: "확인", priority: .dm,
            deliveredDate: Date(timeIntervalSince1970: 1_796_173_260), isTest: false, channelId: "302", attachment: attachment, channelSeq: 1
        )
        let view = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 400),
            card: ChannelCard(channelId: "302", title: "디자인팀", messages: [message]),
            isHighlighted: false, scale: .medium, fontMultiplier: 1.6,
            onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {}, onOpenAttachmentLink: { _ in }
        )
        view.layoutSubtreeIfNeeded()
        let title = try XCTUnwrap(textFields(in: view).first { $0.stringValue.hasPrefix("빌드 결과") })
        let drawn = title.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        // A single-line field takes its baseline from its own font, not from the string's.
        XCTAssertTrue(title.usesSingleLineMode)
        XCTAssertEqual(title.font?.pointSize, drawn?.pointSize)
    }

    /// Redrawing large text through a layer's backing store makes Core Animation hold tens of megabytes for a second.
    func testStandbyClockSuppliesItsOwnBitmap() throws {
        var now = Date(timeIntervalSince1970: 1_796_173_260)
        let settings = SettingsSnapshot(fontScalePercent: FontScale.maxPercent)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 960, height: 540),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { now }
        )
        defer { board.close() }
        board.update(snapshot: BoardSnapshot(cards: []), settings: settings)
        board.orderFrontRegardless()
        let content = try XCTUnwrap(board.contentView)
        let clock = try XCTUnwrap(board.standbyViewForTesting?.clockViewForTesting)

        func image() throws -> CGImage {
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            CATransaction.flush()
            let deadline = Date().addingTimeInterval(30)
            while ownBitmap(of: clock) == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            return try XCTUnwrap(ownBitmap(of: clock))
        }

        let first = try image()
        let scale = board.backingScaleFactor
        XCTAssertEqual(CGFloat(first.width), (clock.bounds.width * scale).rounded(.up))
        XCTAssertEqual(CGFloat(first.height), (clock.bounds.height * scale).rounded(.up))
        let firstTime = try XCTUnwrap(clock.accessibilityValue() as? String)

        board.update(snapshot: BoardSnapshot(cards: []), settings: settings)
        XCTAssertTrue(try image() === first, "an unchanged minute must not redraw")

        now += 60
        board.update(snapshot: BoardSnapshot(cards: []), settings: settings)
        XCTAssertFalse(try image() === first)
        XCTAssertNotEqual(clock.accessibilityValue() as? String, firstTime)
    }

    func testStandbyClockLooksLikeSystemLabel() throws {
        let standby = BoardStandbyView(
            connectionStatus: .connected,
            snoozedCards: [],
            settings: SettingsSnapshot(fontScalePercent: FontScale.maxPercent),
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: Date(timeIntervalSince1970: 1_796_173_260)
        )
        let clock = standby.clockViewForTesting
        let label = NSTextField(labelWithString: try XCTUnwrap(clock.accessibilityValue() as? String))
        label.font = .monospacedDigitSystemFont(ofSize: standby.clockFontSizeForTesting, weight: .light)
        label.textColor = .white
        label.sizeToFit()
        let size = label.frame.size
        XCTAssertEqual(clock.intrinsicContentSize, label.intrinsicContentSize)

        func ink(_ view: NSView) throws -> [CGFloat] {
            let window = NSPanel(
                contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSView(frame: NSRect(origin: .zero, size: size))
            window.contentView = host
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = host.bounds
            host.addSubview(view)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return (0..<bitmap.pixelsHigh).flatMap { y in
                (0..<bitmap.pixelsWide).map { bitmap.colorAt(x: $0, y: y)?.alphaComponent ?? 0 }
            }
        }

        let expected = try ink(label)
        let actual = try ink(clock)
        XCTAssertEqual(actual.count, expected.count)
        let difference = zip(actual, expected).reduce(0) { $0 + abs($1.0 - $1.1) }
        XCTAssertGreaterThan(expected.reduce(0, +), 1_000)
        XCTAssertLessThan(difference / expected.reduce(0, +), 0.05)
    }

    private func bodyFontSize(_ field: NSTextField) -> CGFloat {
        let text = field.attributedStringValue
        var largest: CGFloat = 0
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            largest = max(largest, (value as? NSFont)?.pointSize ?? 0)
        }
        return largest
    }

    private func collectSubviews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        root.subviews.flatMap { sub -> [T] in
            ((sub as? T).map { [$0] } ?? []) + collectSubviews(ofType: type, in: sub)
        }
    }

    func testSettingsWindowFontScaleResetButtonRestoresDefault100Percent() {
        var selectedPercents: [Int] = []
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectFontScalePercent = { selectedPercents.append($0) }

        func makeState(percent: Int) -> QuickControlState {
            let display = DisplayDescriptor(
                displayId: 1,
                name: "Offscreen Display",
                frame: DisplayRect(x: 0, y: 0, width: 1280, height: 800),
                visibleFrame: DisplayRect(x: 0, y: 0, width: 1280, height: 775),
                isPrimary: true
            )
            return QuickControlState(
                settings: SettingsSnapshot(fontScalePercent: percent),
                connectionStatus: .connected,
                displays: [display],
                resolvedDisplay: display,
                targetDisplayName: display.name,
                highPriorityItems: [],
                recentItems: [],
                dismissedHistory: [],
                snoozedCards: [],
                roomRuleOptions: [],
                visibleCount: 0,
                hasPinnedCards: false,
                hasUnpinnedCards: false,
                isSummarizerAvailable: true,
                updateStatus: .idle,
                loginItemState: nil,
                appVersion: "1.13.1",
                now: Date(timeIntervalSince1970: 1_800_000_000),
                calendar: Calendar(identifier: .gregorian)
            )
        }

        let controller = SettingsWindowController(state: makeState(percent: 100), callbacks: callbacks)
        defer { controller.close() }

        let resetBtn = controller.fontScaleResetButtonForTesting
        XCTAssertEqual(resetBtn.title, "100%")
        XCTAssertFalse(resetBtn.isEnabled)

        controller.refresh(state: makeState(percent: 135))
        XCTAssertTrue(resetBtn.isEnabled)
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "135%")

        resetBtn.sendAction(resetBtn.action, to: resetBtn.target)
        XCTAssertEqual(selectedPercents, [100])
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "100%")
        XCTAssertFalse(resetBtn.isEnabled)
    }

    func testBannerHeaderDoesNotCollapseOrClipAtMaxFontScale() {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let identity = ThreadIdentity(channelId: "301", parentRoom: "플랫폼개발팀 공지방", topic: "배포 일정 확인")
        let title = "\(identity.parentRoom) | \(identity.topic)"
        let first = DoorayNotification(
            title: title, subtitle: nil, body: "김개발: @김개발 확인 부탁드립니다",
            sender: "김개발", cleanBody: "@김개발 확인 부탁드립니다", priority: .mention,
            deliveredDate: now, isTest: false, channelId: "301", thread: identity, channelSeq: 1
        )
        let second = DoorayNotification(
            title: title, subtitle: nil, body: "박리드: 확인했습니다",
            sender: "박리드", cleanBody: "확인했습니다", priority: .group,
            deliveredDate: now.addingTimeInterval(5), isTest: false, channelId: "301", thread: identity, channelSeq: 2
        )
        let settings = SettingsSnapshot(displayMode: .banner, fontScalePercent: FontScale.maxPercent)
        let panel = BannerPanel(notification: first, settings: settings, nowProvider: { now })
        defer { panel.close() }
        panel.onSnoozeRequested = { _ in }
        panel.coalesce(second)

        XCTAssertEqual(panel.layoutIssuesForTesting, [])
        XCTAssertGreaterThan(panel.titleWidthForTesting, 40)
    }

    func testSmallestBoardWindowCardsRemainReadableAtMaxFontScale() {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let mainCards: [ChannelCard] = (1...5).map { idx in
            let chId = "\(400 + idx)"
            let note = DoorayNotification(
                title: "대화방 \(idx)", subtitle: nil,
                body: "김개발: 메시지 본문 확인 부탁드립니다 \(idx)", sender: "김개발",
                cleanBody: "메시지 본문 확인 부탁드립니다 \(idx)", priority: idx == 1 ? .mention : .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(idx)), isTest: false,
                channelId: chId, channelSeq: Int64(idx)
            )
            return ChannelCard(
                channelId: chId,
                title: "대화방 \(idx)",
                messages: [note],
                isPinned: idx == 1,
                isVIP: idx == 2
            )
        }
        let botCard = ChannelCard(
            channelId: "499",
            title: "[CI] 빌드 알림",
            messages: [
                DoorayNotification(
                    title: "[CI] 빌드 알림", subtitle: nil,
                    body: "빌드 성공", sender: nil, cleanBody: "빌드 성공",
                    priority: .bot, deliveredDate: now, isTest: false, channelId: "499", channelSeq: 99
                ),
            ]
        )
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard, fontScalePercent: FontScale.maxPercent)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: BoardWindowGeometry.minimumWidth, height: BoardWindowGeometry.minimumHeight),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { now }
        )
        defer { board.close() }
        board.update(snapshot: BoardSnapshot(cards: mainCards + [botCard]), settings: settings)
        board.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(board.cardViewsForTesting.count, mainCards.count)
        for cardView in board.cardViewsForTesting {
            XCTAssertEqual(cardView.layoutIssuesForTesting, [], "card \(cardView.displayedTitleTextForTesting ?? "")")
        }
    }
}
