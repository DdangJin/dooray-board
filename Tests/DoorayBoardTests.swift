import AppKit
import Foundation

private final class TestRunner {
    private(set) var passed = 0
    private(set) var failed = 0

    func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            let shortFile = URL(fileURLWithPath: file).lastPathComponent
            fputs("[FAIL] \(shortFile):\(line) — \(message)\n", stderr)
        }
    }

    func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: String = #file, line: Int = #line) {
        if actual == expected {
            passed += 1
        } else {
            failed += 1
            let shortFile = URL(fileURLWithPath: file).lastPathComponent
            fputs("[FAIL] \(shortFile):\(line) — \(message): expected '\(expected)', got '\(actual)'\n", stderr)
        }
    }
}

private struct PreferencesBackup {
    private let keys = [
        "displayStyle", "filterMode", "includeChannelMention", "mentionKeywords",
        "mutedTitles", "cachedTitleToChannelId", "doorayMemberId",
        "targetDisplayName", "targetDisplayId", "toastDuration", "toastPosition",
        "isPaused", "pausedUntil", "quietHoursOption", "quietHoursOverrideUntil",
        "focusSyncOverrideUntil", "syncWithMacOSFocus", "fontScale", "backdropOpacity",
        "autoExpireMinutes", "keepHighPriorityOnAutoExpire", "playSoundOnHighPriority",
        "isBoardHidden", "dimStandbyMode", "hideFromScreenSharing", "enableGlobalHotKeys",
    ]
    private var snapshot: [String: Any] = [:]
    private let savedCliOverride: String?
    private let savedFocusActive: Bool

    init() {
        let defaults = UserDefaults.standard
        for k in keys {
            if let v = defaults.object(forKey: k) {
                snapshot[k] = v
            }
        }
        savedCliOverride = Preferences.shared.cliDisplayOverride
        savedFocusActive = Preferences.shared.isMacOSFocusCurrentlyActive
    }

    func restore() {
        let defaults = UserDefaults.standard
        for k in keys {
            if let v = snapshot[k] {
                defaults.set(v, forKey: k)
            } else {
                defaults.removeObject(forKey: k)
            }
        }
        Preferences.shared.cliDisplayOverride = savedCliOverride
        Preferences.shared.isMacOSFocusCurrentlyActive = savedFocusActive
    }
}

private func resetCleanTestPreferences() {
    let prefs = Preferences.shared
    prefs.displayStyle = .dedicatedBoard
    prefs.filterMode = .priorityAll
    prefs.includeChannelMention = false
    prefs.mentionKeywords = ["@김개발"]
    prefs.mutedTitles = []
    prefs.isPaused = false
    prefs.pausedUntil = nil
    prefs.quietHoursOption = .off
    prefs.quietHoursOverrideUntil = nil
    prefs.focusSyncOverrideUntil = nil
    prefs.syncWithMacOSFocus = false
    prefs.isMacOSFocusCurrentlyActive = false
    prefs.fontScale = .normal
    prefs.backdropOpacity = .normal
    prefs.autoExpireOption = .off
    prefs.keepHighPriorityOnAutoExpire = true
    prefs.isBoardHidden = true
    prefs.dimStandbyMode = false
    prefs.toastDuration = 6.0
    prefs.toastPosition = .topRight
    prefs.cliDisplayOverride = nil
}

private func collectSubviews<T: NSView>(ofType _: T.Type, in root: NSView) -> [T] {
    var result: [T] = []
    if let match = root as? T {
        result.append(match)
    }
    for sub in root.subviews {
        result.append(contentsOf: collectSubviews(ofType: T.self, in: sub))
    }
    return result
}

private func relativeLuminance(of color: NSColor) -> CGFloat? {
    guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
    return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
}

private func runAllTests() -> Int32 {
    let backup = PreferencesBackup()
    defer { backup.restore() }

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let t = TestRunner()
    resetCleanTestPreferences()

    // 1. Text normalization & MessageParser
    let norm = DoorayTextNormalizer.normalizeMentions("확인 부탁 [@김개발](dooray://123/members/456)")
    t.expectEqual(norm, "확인 부탁 @김개발", "Dooray mention markdown stripped cleanly")

    let botParse = MessageParser.parse(body: "Dooray! 업무: 새 댓글이 등록되었습니다")
    t.expectEqual(botParse.sender, "Dooray! 업무", "Dooray! prefix parses exclamation mark")
    t.expectEqual(botParse.cleanBody, "새 댓글이 등록되었습니다", "Dooray! remainder trimmed")

    let proseParse = MessageParser.parse(body: "Re: 내일 일정 공유합니다")
    t.expect(proseParse.sender == nil, "Prose Re: prefix should not be treated as sender")

    let timeParse = MessageParser.parse(body: "14:00: 회의 시작합니다")
    t.expect(timeParse.sender == nil, "Clock prefix 14:00: should not be treated as sender")

    let fenceParse = MessageParser.parse(body: "박리드: ```swift\nlet x = 1\n```")
    t.expectEqual(fenceParse.sender, "박리드", "Human sender extracted before code fence")
    t.expectEqual(fenceParse.cleanBody, "let x = 1", "Markdown fence markers stripped")

    // 2. Priority classification & MentionHighlighter boundaries
    t.expectEqual(
        NotificationClassifier.classify(title: "Dooray! 업무", rawBody: botParse.cleanBody, parsedSender: botParse.sender),
        .bot,
        "Dooray! 업무 classified as bot, not DM"
    )
    t.expectEqual(
        NotificationClassifier.classify(title: "이디자인", rawBody: "잠시 통화 가능하신가요?", parsedSender: nil),
        .dm,
        "No sender prefix without bot signals classifies as 1:1 DM"
    )
    t.expectEqual(
        NotificationClassifier.classify(title: "장애 알람방", rawBody: "확인했습니다", parsedSender: "박리드"),
        .group,
        "Human message inside alert room classifies as group"
    )
    t.expectEqual(
        NotificationClassifier.classify(title: "Dooray! News", rawBody: "댓글에 @김개발 멘션", parsedSender: nil),
        .mention,
        "Configured mention keyword promotes Dooray! News to P1 mention"
    )

    Preferences.shared.includeChannelMention = true
    t.expectEqual(
        MentionHighlighter.matchRanges(in: "contact dev@all.com for info").count,
        0,
        "Email address dev@all.com excluded by Unicode scalar boundary"
    )
    t.expectEqual(
        MentionHighlighter.matchRanges(in: "긴급 공지 @All 확인해주세요").count,
        1,
        "Standalone @All matched when includeChannelMention enabled"
    )
    Preferences.shared.includeChannelMention = false

    // 3. Deep link, cookie hosts & attachment URL validation
    t.expectEqual(DoorayDeepLinkResolver.sanitizeDomain("https://example.dooray.com/"), "example.dooray.com", "sanitizeDomain trims scheme and slash")
    t.expect(DoorayDeepLinkResolver.sanitizeDomain("bad host!name") == nil, "sanitizeDomain rejects spaces/invalid chars")
    t.expect(DoorayDeepLinkResolver.isStrictAsciiDigits("4218237920827996422"), "Valid numeric channelId accepted")
    t.expect(!DoorayDeepLinkResolver.isStrictAsciiDigits("1234?foo=bar"), "Non-digit query injection rejected")

    let httpAtt = NotificationAttachment(title: "t", text: nil, titleLink: "https://example.dooray.com/task/1", colorHex: "#6a7dd0")
    let jsAtt = NotificationAttachment(title: "t", text: nil, titleLink: "javascript:alert(1)", colorHex: nil)
    let fileAtt = NotificationAttachment(title: "t", text: nil, titleLink: "file:///etc/passwd", colorHex: nil)
    t.expect(httpAtt.validLinkURL != nil, "https link valid")
    t.expect(jsAtt.validLinkURL == nil, "javascript scheme rejected")
    t.expect(fileAtt.validLinkURL == nil, "file scheme rejected")

    t.expect(!DoorayAttachmentEnricher.candidateCookieHosts(for: "acme.dooray.com").contains(".dooray.com"), "candidateCookieHosts never injects .dooray.com for dooray.com tenants")
    t.expect(DoorayAttachmentEnricher.candidateCookieHosts(for: "acme.dooray.com") == [".acme.dooray.com", "acme.dooray.com"], "dooray.com tenant uses exact host + subdomain dot host only")
    t.expect(DoorayAttachmentEnricher.candidateCookieHosts(for: "chat.corp.example.com").contains(".corp.example.com"), "Multi-level private domain keeps corporate parent cookie host")
    t.expect(DoorayAttachmentEnricher.candidateCookieHosts(for: nil).isEmpty, "Empty/nil apiHost yields empty cookie hosts")

    // 4. Contextual Snooze & Quiet Hours
    let cal = Calendar(identifier: .gregorian)
    let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10, minute: 0))!
    let afternoon = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15, minute: 0))!
    let evening = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 19, minute: 0))!
    t.expectEqual(ContextualSnoozeHelper.options(now: morning, calendar: cal).count, 3, "Morning offers 14:00, 18:00, tomorrow 09:00")
    t.expectEqual(ContextualSnoozeHelper.options(now: afternoon, calendar: cal).count, 2, "Afternoon offers 18:00, tomorrow 09:00")
    let eveOpts = ContextualSnoozeHelper.options(now: evening, calendar: cal)
    t.expectEqual(eveOpts.count, 1, "Evening offers tomorrow 09:00 only")
    t.expectEqual(eveOpts.first?.title, "내일 오전 9시 (내일 09:00)", "Tomorrow morning label matches")

    let sameDayWake = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 14, minute: 0))!
    let nextDayWake = cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9, minute: 0))!
    t.expectEqual(ContextualSnoozeHelper.formatWakeTime(sameDayWake, relativeTo: morning, calendar: cal), "14:00", "Same-day wake formats HH:mm")
    t.expectEqual(ContextualSnoozeHelper.formatWakeTime(nextDayWake, relativeTo: morning, calendar: cal), "내일 09:00", "Next-day wake prefixes 내일")

    let weekendSat = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 12, minute: 0))!
    t.expect(QuietHoursOption.weekdays9to18.isQuiet(at: weekendSat), "Weekend is quiet for weekdays9to18")

    // 5. FocusModeWatcher JSON parser
    let nowRef = Date().timeIntervalSinceReferenceDate
    let futureJson = """
    {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(nowRef + 600)}}]}]}
    """.data(using: .utf8)!
    if case .active(let endDate) = FocusModeWatcher.parseAssertionsData(futureJson) {
        t.expect(endDate != nil, "Focus active parses future end date")
    } else {
        t.expect(false, "Expected Focus active for future end date")
    }

    let expiredJson = """
    {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(nowRef - 60)}}]}]}
    """.data(using: .utf8)!
    if case .inactive = FocusModeWatcher.parseAssertionsData(expiredJson) {
        t.expect(true, "Expired end date treated as inactive")
    } else {
        t.expect(false, "Expected Focus inactive for expired end date")
    }

    if case .transientParseError = FocusModeWatcher.parseAssertionsData(Data("{bad json".utf8)) {
        t.expect(true, "Malformed JSON produces transientParseError")
    } else {
        t.expect(false, "Expected transientParseError on malformed JSON")
    }

    // 6. ToastManager state machine: batching, snooze symmetry, enrichment, filter, undo order
    let tm = ToastManager()
    defer {
        tm.dismissAll()
        tm.stop()
    }

    let dmNotif = DoorayNotification(recId: 1, title: "이디자인", subtitle: nil, body: "DM 확인 부탁해요", deliveredDate: Date().addingTimeInterval(-30), isTest: false, channelId: "1001")
    let groupNotif = DoorayNotification(recId: 2, title: "백엔드 채널", subtitle: nil, body: "최백엔드: PR 머지 완료", deliveredDate: Date().addingTimeInterval(-20), isTest: false, channelId: "1002")
    let botNotif = DoorayNotification(recId: 3, title: "Dooray! News", subtitle: nil, body: "Comment", deliveredDate: Date().addingTimeInterval(-10), isTest: false, channelId: nil)
    tm.showBatch([botNotif, groupNotif, dmNotif])

    t.expectEqual(tm.boardGroups.count, 3, "showBatch inserts 3 groups in one pass")
    t.expectEqual(tm.boardGroups[0].highestPriority, .dm, "Sorted priority places DM before group/bot")
    t.expectEqual(tm.boardGroups[1].highestPriority, .group, "Sorted priority places group in middle")
    t.expectEqual(tm.boardGroups[2].highestPriority, .bot, "Sorted priority places bot last")

    // Undo order: clear unpinned cards and verify top card restores first
    let groupId = tm.boardGroups[1].id
    tm.togglePin(id: tm.boardGroups[0].id) // pin DM
    tm.clearBoard(includePinned: false)
    t.expectEqual(tm.boardGroups.count, 1, "clearBoard(includePinned: false) preserves pinned DM card")
    t.expectEqual(tm.dismissedHistory.first?.title, "백엔드 채널", "Undo history preserves top cleared card first via .reversed()")
    _ = tm.restoreLastDismissed()
    _ = tm.restoreLastDismissed()
    t.expectEqual(tm.boardGroups.count, 3, "Restoring both dismissed cards recovers all 3 groups")
    t.expectEqual(tm.boardGroups[1].id, groupId, "Restored group keeps identity")

    // Snooze + channel backfill + attachment cachedAttachment + mention promotion auto-wake
    let botGroupId = tm.boardGroups.first(where: { $0.title == "Dooray! News" })!.id
    tm.snoozeGroup(id: botGroupId, duration: 1800)
    t.expectEqual(tm.boardGroups.count, 2, "Snoozed card moves out of boardGroups")
    t.expectEqual(tm.snoozedCards.count, 1, "Snoozed card added to snoozedCards")

    let backfilledForSnoozed = tm.backfillChannelId(title: "Dooray! News", channelId: "9999")
    t.expectEqual(backfilledForSnoozed.count, 1, "backfillChannelId returns backfilled snoozed messages for enrichment")
    t.expectEqual(tm.snoozedCards.first?.group.channelId, "9999", "Snoozed group updated with discovered channelId")

    let attWithMention = NotificationAttachment(
        title: "플랫폼개발팀/101: 배포 승인 요청",
        text: "@김개발 프로덕션 반영 승인 부탁드립니다.",
        titleLink: "https://example.dooray.com/task/101",
        colorHex: "#6a7dd0"
    )
    let applied = tm.applyAttachment(notificationId: botNotif.id, attachment: attWithMention)
    t.expect(applied, "applyAttachment finds snoozed notification")
    t.expect(tm.cachedAttachment(forNotificationId: botNotif.id) != nil, "cachedAttachment locates enriched attachment")
    t.expectEqual(tm.snoozedCards.count, 0, "Mention promotion auto-wakes snoozed card onto board")
    t.expect(tm.boardGroups.contains(where: { $0.title == "Dooray! News" && $0.highestPriority == .mention }), "Auto-woken card promoted to .mention")

    // Re-snooze a group card, switch filter to dmAndMentionOnly, verify non-P1 snoozed card filtered out
    let beGroupId = tm.boardGroups.first(where: { $0.title == "백엔드 채널" })!.id
    tm.snoozeGroup(id: beGroupId, duration: 1800)
    t.expectEqual(tm.snoozedCards.count, 1, "Group card snoozed cleanly")
    Preferences.shared.filterMode = .dmAndMentionOnly
    tm.applyFilterChanges()
    t.expectEqual(tm.snoozedCards.count, 0, "applyFilterChanges strips non-P1 snoozed groups in dmAndMentionOnly")
    Preferences.shared.filterMode = .priorityAll

    // Duplicate snooze merge by channelId + read-sync removal
    tm.dismissAll()
    let group2a = DoorayNotification(recId: 10, title: "모바일팀", subtitle: nil, body: "김모바일: 첫 메시지", deliveredDate: Date().addingTimeInterval(-10), isTest: false, channelId: "2002")
    let group2b = DoorayNotification(recId: 11, title: "모바일팀", subtitle: nil, body: "김모바일: 두번째 메시지", deliveredDate: Date(), isTest: false, channelId: "2002")
    tm.showBatch([group2a])
    let group2aId = tm.boardGroups.first(where: { $0.channelId == "2002" })!.id
    tm.clearBoard(includePinned: true) // puts group2a at top of dismissedHistory
    tm.show(group2b)
    let mId2 = tm.boardGroups.first(where: { $0.channelId == "2002" })!.id
    tm.snoozeGroup(id: mId2, duration: 1800)
    _ = tm.restoreDismissed(id: group2aId) // restores group2a into boardGroups
    let mId1 = tm.boardGroups.first(where: { $0.channelId == "2002" })!.id
    tm.snoozeGroup(id: mId1, duration: 1800) // must merge with snoozed group2b by channelId
    t.expectEqual(tm.snoozedCards.count, 1, "snoozeGroup merges duplicate snoozed entries by channelId")
    t.expectEqual(tm.snoozedCards.first?.group.messages.count, 2, "Merged snoozed card retains both messages")
    tm.markChannelRead(channelId: "2002", knownTitles: [])
    t.expectEqual(tm.snoozedCards.count, 0, "markChannelRead clears matching snoozed card")

    // Wake on new incoming message preserves snoozed messages
    let group3a = DoorayNotification(recId: 12, title: "QA팀", subtitle: nil, body: "최QA: 기존 알림", deliveredDate: Date().addingTimeInterval(-15), isTest: false, channelId: "2004")
    let group3b = DoorayNotification(recId: 13, title: "QA팀", subtitle: nil, body: "최QA: 신규 알림", deliveredDate: Date(), isTest: false, channelId: "2004")
    tm.showBatch([group3a])
    tm.snoozeGroup(id: tm.boardGroups.first(where: { $0.channelId == "2004" })!.id, duration: 1800)
    tm.show(group3b)
    t.expectEqual(tm.snoozedCards.count, 0, "New incoming message wakes snoozed card")
    t.expectEqual(tm.boardGroups.first(where: { $0.channelId == "2004" })?.messages.count, 2, "Woken card preserves prior snoozed message alongside new message")
    tm.markChannelRead(channelId: "2004", knownTitles: [])

    // Wake overdue snoozed cards & banner wakeup feedback
    let sNotif = DoorayNotification(recId: 12, title: "기획팀", subtitle: nil, body: "검토 완료", deliveredDate: Date(), isTest: true, channelId: "3003")
    tm.show(sNotif)
    let sId = tm.boardGroups.first(where: { $0.channelId == "3003" })!.id
    tm.snoozeGroup(id: sId, duration: 1800)
    if let firstScreen = NSScreen.screens.first {
        Preferences.shared.cliDisplayOverride = firstScreen.localizedName
        Preferences.shared.displayStyle = .banner
        tm.wakeSnoozedGroup(id: sId)
        t.expect(tm.activePanelsCountForTesting >= 1, "Waking snoozed card in .banner mode displays banner instead of silent drop")
        tm.dismissAll()
    }
    Preferences.shared.displayStyle = .dedicatedBoard
    Preferences.shared.cliDisplayOverride = nil

    // 7. AppKit UI, Light Mode color check, VoiceOver tree & header width tests
    var aquaFailure = false
    if let aqua = NSAppearance(named: .aqua) {
        aqua.performAsCurrentDrawingAppearance {
            let bannerPanel = ToastPanel(notification: DoorayNotification(
                recId: 20,
                title: "Dooray! News",
                subtitle: nil,
                body: "박리드: 배너 라이트모드 본문 테스트",
                deliveredDate: Date(),
                isTest: true,
                attachment: httpAtt
            ))
            t.expect(bannerPanel.styleMask.contains(.nonactivatingPanel), "ToastPanel uses nonactivatingPanel")
            t.expect(!bannerPanel.canBecomeKey && !bannerPanel.canBecomeMain, "ToastPanel never steals key/main focus")
            t.expectEqual(bannerPanel.appearance?.name, .darkAqua, "ToastPanel enforces darkAqua")

            if let root = bannerPanel.contentView {
                t.expect(root is ToastCardView, "ToastPanel root contentView is ToastCardView")
                t.expectEqual(root.isAccessibilityElement(), false, "ToastCardView is container (false) so children stay reachable")
                t.expectEqual(root.accessibilityRole(), .group, "ToastCardView has .group role")
                t.expect((root.accessibilityLabel() ?? "").contains("Dooray! News"), "ToastCardView exposes descriptive accessibilityLabel")

                for field in collectSubviews(ofType: NSTextField.self, in: root) {
                    let attr = field.attributedStringValue
                    if attr.string.contains("배너 라이트모드 본문 테스트") || attr.string.contains("첨부") {
                        if let fg = attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                           let lum = relativeLuminance(of: fg),
                           lum < 0.45 {
                            aquaFailure = true
                        }
                    }
                }
            }
            bannerPanel.markClosing()
            bannerPanel.close()
        }
    }
    t.expect(!aquaFailure, "ToastPanel body & attachment text stay bright in macOS Light Mode")

    let numBtn = PillActionButton(title: "3", leadingSymbol: "gearshape.fill", toolTip: "필터 · 숨긴 대화방(3) · 표시 방식 설정")
    t.expectEqual(numBtn.isAccessibilityElement(), true, "PillActionButton is accessibility element")
    t.expectEqual(numBtn.accessibilityRole(), .button, "PillActionButton has .button role")
    t.expect((numBtn.accessibilityLabel() ?? "").contains("숨긴 대화방(3)"), "Numeric-only PillActionButton prefers descriptive toolTip for VoiceOver")

    let botSample = ChannelCardGroup(
        channelId: "4001",
        title: "GitHub Actions",
        messages: [DoorayNotification(recId: 21, title: "GitHub Actions", subtitle: nil, body: "GitHub Bot: build passed", deliveredDate: Date(), isTest: true, channelId: "4001", attachment: httpAtt)]
    )
    let cardView = BoardCardView(
        frame: NSRect(x: 0, y: 0, width: 420, height: 220),
        group: botSample,
        isHighlighted: true,
        scale: .medium,
        onActivate: {},
        onDismiss: {},
        onMute: {},
        onTogglePin: {},
        onSnooze: { _ in },
        onOpenAttachmentLink: { _ in }
    )
    t.expectEqual(cardView.isAccessibilityElement(), false, "BoardCardView acts as VoiceOver container")
    t.expectEqual(cardView.accessibilityRole(), .group, "BoardCardView uses .group role")
    t.expect((cardView.accessibilityLabel() ?? "").contains("GitHub Actions"), "BoardCardView summary includes room title")

    let tickerView = BotTickerBarView(frame: NSRect(x: 0, y: 0, width: 800, height: 38), botGroups: [botSample], onActivate: { _ in }, onDismissAll: {})
    t.expectEqual(tickerView.isAccessibilityElement(), false, "BotTickerBarView acts as VoiceOver container")
    t.expectEqual(tickerView.accessibilityRole(), .group, "BotTickerBarView uses .group role")

    // Narrow & portrait DedicatedBoardPanel header layout check with ALL pills visible
    Preferences.shared.filterMode = .dmAndMentionOnly
    Preferences.shared.isPaused = true
    let allGroups = [
        ChannelCardGroup(channelId: "1", title: "프로덕션 배포방", messages: [DoorayNotification(recId: 1, title: "프로덕션 배포방", subtitle: nil, body: "@김개발 확인 요청", deliveredDate: Date(), isTest: true, channelId: "1")], isPinned: true),
        botSample,
    ]
    for size in [NSSize(width: 960, height: 540), NSSize(width: 720, height: 1280)] {
        let board = DedicatedBoardPanel(frame: NSRect(origin: .zero, size: size))
        board.update(
            groups: allGroups,
            watcherStatus: .permissionDenied(rc: 14),
            highlightedGroupId: nil,
            pulseHighPriority: false,
            undoTitle: "이디자인",
            snoozedSummaries: [(id: UUID(), title: "기획팀", wakeAt: Date().addingTimeInterval(900))]
        )
        board.contentView?.layoutSubtreeIfNeeded()
        let leftRect = board.headerLeftFrameForTesting
        let rightRect = board.headerRightFrameForTesting
        t.expect(leftRect.maxX <= rightRect.minX + 0.5, "Header stacks do not overlap at \(Int(size.width))x\(Int(size.height)) (leftMaxX=\(leftRect.maxX), rightMinX=\(rightRect.minX))")
        t.expect(!board.canBecomeKey && !board.canBecomeMain, "DedicatedBoardPanel never steals key/main focus")
        t.expectEqual(board.appearance?.name, .darkAqua, "DedicatedBoardPanel enforces darkAqua")

        let botMenu = board.buildBotTickerMenu(for: [botSample])
        let firstItem = botMenu.items.first
        t.expect(firstItem?.action != nil && firstItem?.submenu == nil, "Top-level bot ticker item has clickable action and no blocking submenu")
        t.expect(botMenu.items.contains(where: { $0.title.contains("개별 관리") && $0.submenu != nil }), "Bot ticker menu includes '개별 관리' submenu")
        board.close()
    }

    print("DoorayBoardTests: \(t.passed) passed, \(t.failed) failed")
    return t.failed == 0 ? 0 : 1
}

private enum ScreenshotRenderer {
    static func renderAll(to outputDir: String) -> Int32 {
        let backup = PreferencesBackup()
        defer { backup.restore() }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        resetCleanTestPreferences()
        Preferences.shared.isBoardHidden = false
        Preferences.shared.targetDisplayName = "Studio Display"
        Preferences.shared.fontScale = .normal
        Preferences.shared.backdropOpacity = .normal
        Preferences.shared.dimStandbyMode = false
        Preferences.shared.mentionKeywords = ["@김개발"]
        Preferences.shared.filterMode = .priorityAll

        let fm = FileManager.default
        try? fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        let now = Date()
        let boardSize = NSSize(width: 1920, height: 1080)

        // 1. board-multi.png (4 main cards + 2 snoozed header badge + 2 bot ticker bar)
        let mentionAtt = NotificationAttachment(
            title: "플랫폼개발팀/412: v1.8.0 배포 체크리스트 승인 요청",
            text: "@김개발 스테이징 검증 완료되었으니 프로덕션 배포 검토 부탁드립니다.",
            titleLink: "https://example.dooray.com/project/tasks/412",
            colorHex: "#ff9f0a",
            extraCount: 1
        )
        let multiMention = ChannelCardGroup(
            channelId: "101",
            title: "프로덕션 배포 · 릴리즈",
            messages: [
                DoorayNotification(recId: 101, title: "프로덕션 배포 · 릴리즈", subtitle: nil, body: "박리드: @김개발 오늘 15:00 배포 게이트 확인 부탁드립니다.", deliveredDate: now.addingTimeInterval(-95), isTest: false, channelId: "101", attachment: mentionAtt),
            ],
            isPinned: true
        )
        let multiDM = ChannelCardGroup(
            channelId: "102",
            title: "이디자인",
            messages: [
                DoorayNotification(recId: 102, title: "이디자인", subtitle: nil, body: "신규 대시보드 다크 모드 시안 피그마에 올려뒀어요! 시간 되실 때 확인 부탁드려요.", deliveredDate: now.addingTimeInterval(-240), isTest: false, channelId: "102"),
            ]
        )
        let multiGroupThread = ChannelCardGroup(
            channelId: "103",
            title: "백엔드 아키텍처 논의",
            messages: [
                DoorayNotification(recId: 105, title: "백엔드 아키텍처 논의", subtitle: nil, body: "정서버: p99 레이턴시 18ms -> 7ms 로 안정화 확인됐습니다.", deliveredDate: now.addingTimeInterval(-420), isTest: false, channelId: "103"),
                DoorayNotification(recId: 104, title: "백엔드 아키텍처 논의", subtitle: nil, body: "최인프라: 캐시 워밍업 배치 14:20에 자동 실행 예약했습니다.", deliveredDate: now.addingTimeInterval(-780), isTest: false, channelId: "103"),
            ]
        )
        let multiDecayed = ChannelCardGroup(
            channelId: "104",
            title: "주간 기술 공유회",
            messages: [
                DoorayNotification(recId: 103, title: "주간 기술 공유회", subtitle: nil, body: "한QA: 내일 오전 스터디 발표 자료 링크 공유드립니다.", deliveredDate: now.addingTimeInterval(-4200), isTest: false, channelId: "104"),
            ]
        )
        let botNews = ChannelCardGroup(
            channelId: "105",
            title: "Dooray! News",
            messages: [
                DoorayNotification(recId: 106, title: "Dooray! News", subtitle: nil, body: "Dooray! 업무: 2026년 하반기 보안 점검 일정 안내", deliveredDate: now.addingTimeInterval(-300), isTest: false, channelId: "105"),
            ]
        )
        let botCI = ChannelCardGroup(
            channelId: "106",
            title: "GitHub Actions",
            messages: [
                DoorayNotification(recId: 107, title: "GitHub Actions", subtitle: nil, body: "GitHub Bot: main #482 build & Swift regression tests passed", deliveredDate: now.addingTimeInterval(-520), isTest: false, channelId: "106"),
            ]
        )

        renderBoardPNG(
            size: boardSize,
            groups: [multiMention, multiDM, multiGroupThread, multiDecayed, botNews, botCI],
            snoozedSummaries: [(id: UUID(), title: "마케팅 협업 채널", wakeAt: now.addingTimeInterval(1800))],
            undoTitle: "점심 메뉴 투표방",
            dailySummary: "오늘 확인한 알림 14건 · 마지막 14:28",
            to: (outputDir as NSString).appendingPathComponent("board-multi.png")
        )

        // 2. board-attachments.png (2-card attachment spotlight)
        let doorayNewsAtt = NotificationAttachment(
            title: "플랫폼개발팀/412: macOS 알림 보드 v1.8.0 QA 체크리스트",
            text: "@김개발 첨부 본문 내 멘션 키워드가 감지되어 P1 @멘션 카드로 자동 승격되었습니다. 회귀 테스트 40건 및 라이트 모드 가독성 검증을 확인해 주세요.",
            titleLink: "https://example.dooray.com/project/tasks/412",
            colorHex: "#6a7dd0",
            extraCount: 2
        )
        let newsGroup = ChannelCardGroup(
            channelId: "201",
            title: "Dooray! News",
            messages: [
                DoorayNotification(recId: 201, title: "Dooray! News", subtitle: "Dooray Messenger", body: "Comment @김개발", deliveredDate: now.addingTimeInterval(-70), isTest: false, channelId: "201", attachment: doorayNewsAtt),
            ]
        )
        let monitorAtt = NotificationAttachment(
            title: "[WARNING] api-gateway-prod CPU 사용률 임계치 초과",
            text: "Cluster: ap-northeast-2-prod · Threshold: 85% (현재 91.4%, 3분 지속)\n상세 대시보드 링크에서 오토스케일링 이벤트를 확인하세요.",
            titleLink: "https://example.dooray.com/monitoring/alerts/884",
            colorHex: "red",
            extraCount: 1
        )
        let monitorGroup = ChannelCardGroup(
            channelId: "202",
            title: "Monitoring Alerts",
            messages: [
                DoorayNotification(recId: 202, title: "Monitoring Alerts", subtitle: nil, body: "Grafana Bot: Alert firing", deliveredDate: now.addingTimeInterval(-190), isTest: false, channelId: "202", attachment: monitorAtt),
            ],
            isPinned: true
        )
        let extraTickerBot = ChannelCardGroup(
            channelId: "203",
            title: "GitHub Actions",
            messages: [
                DoorayNotification(recId: 203, title: "GitHub Actions", subtitle: nil, body: "GitHub Bot: release-v1.8.0 checks passed", deliveredDate: now.addingTimeInterval(-310), isTest: false, channelId: "203"),
            ]
        )
        renderBoardPNG(
            size: boardSize,
            groups: [newsGroup, monitorGroup, extraTickerBot],
            snoozedSummaries: [],
            undoTitle: nil,
            dailySummary: nil,
            to: (outputDir as NSString).appendingPathComponent("board-attachments.png")
        )

        // 3. board-hero.png (1-card hero mode)
        let heroGroup = ChannelCardGroup(
            channelId: "301",
            title: "프로덕션 배포 · 릴리즈",
            messages: [
                DoorayNotification(recId: 302, title: "프로덕션 배포 · 릴리즈", subtitle: nil, body: "박리드: @김개발 카나리 트래픽 20% 에러율 0.00% 확인했습니다. 전체 전환 진행할까요?", deliveredDate: now.addingTimeInterval(-45), isTest: false, channelId: "301", attachment: mentionAtt),
                DoorayNotification(recId: 301, title: "프로덕션 배포 · 릴리즈", subtitle: nil, body: "이모바일: iOS / macOS 클라이언트 릴리즈 노트 초안 공유 완료했습니다.", deliveredDate: now.addingTimeInterval(-420), isTest: false, channelId: "301"),
            ]
        )
        renderBoardPNG(
            size: boardSize,
            groups: [heroGroup],
            snoozedSummaries: [],
            undoTitle: nil,
            dailySummary: nil,
            to: (outputDir as NSString).appendingPathComponent("board-hero.png")
        )

        // 4. board-standby.png (Clean standby mode)
        renderBoardPNG(
            size: boardSize,
            groups: [],
            snoozedSummaries: [],
            undoTitle: nil,
            dailySummary: "오늘 확인한 알림 14건 · 마지막 14:28",
            to: (outputDir as NSString).appendingPathComponent("board-standby.png")
        )

        print("Rendered 4 screenshots cleanly to \(outputDir)")
        return 0
    }

    private static func renderBoardPNG(
        size: NSSize,
        groups: [ChannelCardGroup],
        snoozedSummaries: [(id: UUID, title: String, wakeAt: Date)],
        undoTitle: String?,
        dailySummary: String?,
        to outputPath: String
    ) {
        let board = DedicatedBoardPanel(frame: NSRect(origin: .zero, size: size))
        board.dailySummaryProvider = { dailySummary }
        board.update(
            groups: groups,
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            highlightedGroupId: groups.first?.id,
            pulseHighPriority: false,
            undoTitle: undoTitle,
            snoozedSummaries: snoozedSummaries
        )
        guard let contentView = board.contentView else {
            board.close()
            return
        }
        contentView.layoutSubtreeIfNeeded()
        let bounds = contentView.bounds
        guard let panelRep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
            board.close()
            return
        }
        panelRep.size = bounds.size
        contentView.cacheDisplay(in: bounds, to: panelRep)

        let width = Int(size.width)
        let height = Int(size.height)
        guard let canvasRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            board.close()
            return
        }
        canvasRep.size = size

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: canvasRep) {
            NSGraphicsContext.current = ctx
            // Subtle deep macOS midnight slate wallpaper behind HUD glass
            let bgGrad = NSGradient(colors: [
                NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.14, alpha: 1.0),
                NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.22, alpha: 1.0),
                NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.11, alpha: 1.0),
            ])
            bgGrad?.draw(in: NSRect(origin: .zero, size: size), angle: 35)
            panelRep.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()

        if let pngData = canvasRep.representation(using: .png, properties: [:]) {
            try? pngData.write(to: URL(fileURLWithPath: outputPath))
        }
        board.close()
    }
}

func runDoorayBoardTestHarness() -> Never {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--render-screenshots"), idx + 1 < args.count {
        exit(ScreenshotRenderer.renderAll(to: args[idx + 1]))
    }
    exit(runAllTests())
}
