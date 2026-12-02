import AppKit
import Foundation
import SQLite3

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
        "useDeepLinkOnCardClick",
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
    prefs.useDeepLinkOnCardClick = true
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

    t.expectEqual(
        DoorayAttachmentEnricher.candidateCookieHosts(for: "acme.dooray.com"),
        [".acme.dooray.com", "acme.dooray.com", ".dooray.com"],
        "dooray.com tenant: exact hosts first, then .dooray.com SSO parent host"
    )
    t.expectEqual(
        DoorayAttachmentEnricher.candidateCookieHosts(for: "beta.gov-dooray.com"),
        [".beta.gov-dooray.com", "beta.gov-dooray.com", ".gov-dooray.com"],
        "gov-dooray.com tenant: exact hosts first, then .gov-dooray.com SSO parent host"
    )
    let corpHosts = DoorayAttachmentEnricher.candidateCookieHosts(for: "chat.corp.example.com")
    t.expectEqual(
        corpHosts,
        [".chat.corp.example.com", "chat.corp.example.com", ".corp.example.com", ".example.com"],
        "Multi-level private domain lists hosts from most to least specific"
    )
    let coKrHosts = DoorayAttachmentEnricher.candidateCookieHosts(for: "chat.corp.co.kr")
    t.expect(coKrHosts.contains(".corp.co.kr"), "Public multi-part suffix keeps registrable parent .corp.co.kr")
    t.expect(!coKrHosts.contains(".co.kr"), "Public multi-part suffix .co.kr is never a cookie host candidate")
    t.expect(DoorayAttachmentEnricher.candidateCookieHosts(for: nil).isEmpty, "Empty/nil apiHost yields empty cookie hosts")
    t.expect(DoorayAttachmentEnricher.candidateCookieHosts(for: "bad host!").isEmpty, "Invalid apiHost yields empty cookie hosts")

    // Tenant domain parsing (dual-domain migration: prefer currentTenantId + accessDomainName)
    let migrationConfig = """
    {"currentTenantId":"t-2","tenantDomains":[
      {"id":"t-1","default":true,"domain":"alpha.dooray.com"},
      {"id":"t-2","default":false,"domain":"alpha.dooray.com","accessDomainName":"beta.dooray.com"}
    ]}
    """.data(using: .utf8)!
    t.expectEqual(DoorayDeepLinkResolver.parseDomain(fromConfigData: migrationConfig) ?? "", "beta.dooray.com", "parseDomain prefers currentTenantId entry and accessDomainName")
    let defaultConfig = """
    {"tenantDomains":[
      {"id":"t-1","default":false,"domain":"first.dooray.com"},
      {"id":"t-2","default":true,"domain":"default.dooray.com"}
    ]}
    """.data(using: .utf8)!
    t.expectEqual(DoorayDeepLinkResolver.parseDomain(fromConfigData: defaultConfig) ?? "", "default.dooray.com", "parseDomain falls back to default tenant entry")
    let firstConfig = """
    {"tenantDomains":[{"id":"t-1","domain":"only.dooray.com"}]}
    """.data(using: .utf8)!
    t.expectEqual(DoorayDeepLinkResolver.parseDomain(fromConfigData: firstConfig) ?? "", "only.dooray.com", "parseDomain falls back to first entry")
    t.expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: Data("{bad".utf8)) == nil, "parseDomain returns nil for invalid JSON")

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

    // Zero-reload & inverted Option-click deep-link policy + card retention until read-sync
    t.expect(
        ToastManager.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: true, optionPressed: false),
        "Default click uses deep link when switching to another channel"
    )
    t.expect(
        !ToastManager.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: true, optionPressed: true),
        "Option-click in default mode activates Messenger without reload"
    )
    t.expect(
        !ToastManager.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: false, optionPressed: false),
        "Disabled deep-link preference activates Messenger without reload"
    )
    t.expect(
        ToastManager.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: false, optionPressed: true),
        "Option-click when deep-link disabled forces deep link to channel"
    )
    t.expect(
        !ToastManager.shouldUseDeepLink(channelId: "5001", activeChannelId: "5001", isDoorayRunning: true, preferDeepLink: true, optionPressed: false),
        "Already active channel skips deep link even when preferDeepLink is true"
    )
    t.expect(
        ToastManager.shouldUseDeepLink(channelId: "5001", activeChannelId: nil, isDoorayRunning: false, preferDeepLink: false, optionPressed: false),
        "Cold-start launch uses deep link to jump directly to channel"
    )
    t.expect(
        !ToastManager.shouldUseDeepLink(channelId: "demo-dm", activeChannelId: nil, isDoorayRunning: false, preferDeepLink: true, optionPressed: true),
        "Non-numeric channelId never builds deep link"
    )

    tm.dismissAll()
    var activatedAppCount = 0
    var openedURLs: [URL] = []
    tm.isDoorayRunningProvider = { true }
    tm.resolveActiveChannelId = { "9999" }
    tm.resolveMemberId = { "123456" }
    tm.activateAppHandler = { activatedAppCount += 1 }
    tm.openURLHandler = { url in
        openedURLs.append(url)
        return true
    }

    let unreadDM = DoorayNotification(recId: 30, title: "김리뷰", subtitle: nil, body: "PR 확인 부탁해요", deliveredDate: Date(), isTest: false, channelId: "5001")
    let unreadNews = DoorayNotification(recId: 31, title: "Dooray! News", subtitle: nil, body: "Comment", deliveredDate: Date().addingTimeInterval(-5), isTest: false, channelId: "5002", attachment: httpAtt)
    tm.showBatch([unreadDM, unreadNews])
    t.expectEqual(tm.boardGroups.count, 2, "Two unread cards queued before click checks")

    let dmGroupId = tm.boardGroups.first(where: { $0.channelId == "5001" })!.id
    let newsGroupId = tm.boardGroups.first(where: { $0.channelId == "5002" })!.id
    let dismissedBeforeClick = tm.dismissedHistory.count

    Preferences.shared.useDeepLinkOnCardClick = true
    tm.activateBoardGroup(id: dmGroupId, optionPressed: true)
    t.expectEqual(activatedAppCount, 1, "Option-click in default mode activates Messenger without reload")
    t.expectEqual(openedURLs.count, 0, "Option-click in default mode does not fire deep link URL")
    t.expectEqual(tm.boardGroups.count, 2, "Card remains on board after Option-click until actually read")

    tm.activateBoardGroup(id: dmGroupId, optionPressed: false)
    t.expectEqual(activatedAppCount + openedURLs.count, 2, "Default click dispatches deep link (or app activation fallback if config missing)")
    t.expectEqual(tm.boardGroups.count, 2, "Card remains on board after default deep-link click until actually read")

    Preferences.shared.useDeepLinkOnCardClick = false
    tm.activateGroupOrBanner(id: dmGroupId, optionPressed: false)
    t.expectEqual(activatedAppCount + openedURLs.count, 3, "Menu jump with deep-link disabled activates Messenger without reload")
    t.expectEqual(tm.boardGroups.count, 2, "Card remains on board after menu jump until read")

    t.expect(tm.openTopPriorityRoom(optionPressed: false), "openTopPriorityRoom activates top P1 card")
    t.expectEqual(activatedAppCount + openedURLs.count, 4, "openTopPriorityRoom dispatches activation without removing card")
    t.expectEqual(tm.boardGroups.count, 2, "openTopPriorityRoom retains board card until read")
    Preferences.shared.useDeepLinkOnCardClick = true

    tm.openGroupAttachmentLink(id: newsGroupId, url: httpAtt.validLinkURL!)
    t.expectEqual(openedURLs.last?.absoluteString ?? "", httpAtt.validLinkURL!.absoluteString, "Attachment link click opens browser URL")
    t.expectEqual(tm.boardGroups.count, 2, "Opening attachment link retains unread card on board")
    t.expectEqual(tm.dismissedHistory.count, dismissedBeforeClick, "Clicking card or attachment link does not archive card as dismissed")

    tm.markChannelRead(channelId: "5001", knownTitles: [])
    t.expectEqual(tm.boardGroups.count, 1, "Read-sync removes only channel actually read in Messenger")
    t.expectEqual(tm.boardGroups.first?.channelId ?? "", "5002", "Unread sibling card stays on board")
    tm.isDoorayRunningProvider = nil
    tm.resolveActiveChannelId = nil
    tm.resolveMemberId = nil
    tm.activateAppHandler = nil
    tm.openURLHandler = nil
    tm.dismissAll()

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
        onActivate: { _ in },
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

    testDoorayLogWatcher(t)
    testUserNotedWatcher(t)
    testAttachmentEnricherMatching(t)

    print("DoorayBoardTests: \(t.passed) passed, \(t.failed) failed")
    return t.failed == 0 ? 0 : 1
}

private func drainMainRunLoop(_ seconds: TimeInterval = 0.05) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

private func makeNotifPlist(title: String, subtitle: String, body: String) -> Data {
    let payload: [String: Any] = [
        "req": [
            "titl": title,
            "subt": subtitle,
            "body": body,
        ],
    ]
    return (try? PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)) ?? Data()
}

private func withTempSQLiteDB(at path: String, _ body: (OpaquePointer) -> Void) {
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
        if db != nil { sqlite3_close(db) }
        return
    }
    defer { sqlite3_close(db) }
    body(db)
}

private func execSQLite(_ db: OpaquePointer, _ sql: String) {
    _ = sqlite3_exec(db, sql, nil, nil, nil)
}

private func insertTestRecord(
    _ db: OpaquePointer,
    recId: Int64,
    appId: Int64,
    deliveredDate: Date,
    data: Data
) {
    let sql = "INSERT INTO record (rec_id, app_id, delivered_date, data) VALUES (?, ?, ?, ?)"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int64(stmt, 1, recId)
    sqlite3_bind_int64(stmt, 2, appId)
    sqlite3_bind_double(stmt, 3, deliveredDate.timeIntervalSinceReferenceDate)
    _ = data.withUnsafeBytes { rawBuf in
        sqlite3_bind_blob(stmt, 4, rawBuf.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    _ = sqlite3_step(stmt)
}

private func testDoorayLogWatcher(_ t: TestRunner) {
    let fm = FileManager.default
    let tempDir = NSTemporaryDirectory() + "doorayboard-logtest-\(UUID().uuidString)"
    let logPath = tempDir + "/log.log"
    try? fm.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: tempDir) }

    // 1. Seed empty log + test split multi-byte UTF-8 line across two incremental reads
    fm.createFile(atPath: logPath, contents: Data())
    let watcher = DoorayLogWatcher(
        logDirPath: tempDir,
        logFilePath: logPath,
        allReadConfirmDelay: 0.08,
        reloadAllReadConfirmDelay: 0.22
    )
    var discovered: [(String, String)] = []
    var readChannels: [String] = []
    var allReadCount = 0
    watcher.onChannelMappingDiscovered = { title, chId in discovered.append((title, chId)) }
    watcher.onChannelRead = { chId, _ in readChannels.append(chId) }
    watcher.onAllRead = { allReadCount += 1 }
    watcher.seedForTesting()

    let utf8Line = "[2026-12-02 10:00:00.000] [info] 노티 :: {\"channelId\":\"55501\",\"title\":\"코어플랫폼\"}\n"
    let utf8Data = Data(utf8Line.utf8)
    // Split right after the first byte of "코" (3-byte UTF-8 sequence starting at title value)
    if let titleMarker = utf8Line.range(of: "코어")?.lowerBound {
        let byteOffset = utf8Line.utf8.distance(from: utf8Line.startIndex, to: titleMarker) + 1
        let chunk1 = utf8Data.prefix(byteOffset)
        let chunk2 = utf8Data.dropFirst(byteOffset)
        if let fh = FileHandle(forWritingAtPath: logPath) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: chunk1)
            try? fh.close()
        }
        watcher.readIncrementalForTesting(emitEvents: true)
        drainMainRunLoop()
        t.expect(watcher.lookupChannelId(forTitle: "코어플랫폼") == nil, "LogWatcher buffers incomplete UTF-8 line until newline")

        if let fh = FileHandle(forWritingAtPath: logPath) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: Data(chunk2))
            try? fh.close()
        }
        watcher.readIncrementalForTesting(emitEvents: true)
        drainMainRunLoop()
    }
    t.expectEqual(watcher.lookupChannelId(forTitle: "코어플랫폼") ?? "", "55501", "LogWatcher decodes split multi-byte UTF-8 line intact once newline arrives")
    t.expect(discovered.contains(where: { $0.0 == "코어플랫폼" && $0.1 == "55501" }), "LogWatcher emits onChannelMappingDiscovered for new room mapping")

    // 2. Two-line TenantDataStore.data :: Set -> onChannelRead + 1.5s ghost-alert suppression + null clear
    let appendBlock: (String) -> Void = { text in
        if let fh = FileHandle(forWritingAtPath: logPath) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: Data(text.utf8))
            try? fh.close()
        }
        watcher.readIncrementalForTesting(emitEvents: true)
        drainMainRunLoop()
    }

    appendBlock("[2026-12-02 10:00:01.000] [info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n")
    t.expectEqual(readChannels.last ?? "", "55501", "LogWatcher TenantDataStore triggers onChannelRead for active channel")
    t.expectEqual(watcher.activeChannelId ?? "", "55501", "LogWatcher tracks activeChannelId")
    let readsAfterOpen = readChannels.count
    appendBlock("[2026-12-02 10:00:01.500] [info] TenantDataStore.data :: Set\n\"55501\" -> \"55501\"\n")
    t.expectEqual(readChannels.count, readsAfterOpen, "LogWatcher ignores no-op TenantDataStore A -> A event")

    let now = Date()
    t.expect(watcher.isAlreadyRead(channelId: "55501", title: "코어플랫폼", deliveredDate: now.addingTimeInterval(1.0)), "LogWatcher suppresses delayed ghost alerts within 1.5s grace window")
    t.expect(!watcher.isAlreadyRead(channelId: "55501", title: "코어플랫폼", deliveredDate: now.addingTimeInterval(3.0)), "LogWatcher allows notifications delivered >1.5s after read")

    let prevReadCount = readChannels.count
    appendBlock("[2026-12-02 10:00:02.000] [info] TenantDataStore.data :: Set\n\"55501\" -> \"null\"\n")
    t.expectEqual(readChannels.count, prevReadCount, "LogWatcher clears active channel on null without firing spurious read")
    t.expect(watcher.activeChannelId == nil, "LogWatcher clears activeChannelId on null")

    // 3. Two-line CountStore.data :: Set -> decrement triggers channel read; transient reload 0 does NOT fire allRead
    appendBlock("[2026-12-02 10:00:03.000] [info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n")
    let readsBeforeCount = readChannels.count
    appendBlock("[2026-12-02 10:00:04.000] [info] CountStore.data :: Set\n5 -> 3\n")
    t.expectEqual(readChannels.count, readsBeforeCount + 1, "LogWatcher CountStore drop triggers onChannelRead when active channel is set")
    t.expectEqual(readChannels.last ?? "", "55501", "LogWatcher CountStore drop uses active channelId")

    // Transient 107 -> 0 -> 107 in same read chunk must cancel allRead
    let allReadBeforeTransient = allReadCount
    appendBlock("[2026-12-02 10:00:04.200] [info] CountStore.data :: Set\n107 -> 0\n[2026-12-02 10:00:04.400] [info] CountStore.data :: Set\n0 -> 107\n")
    drainMainRunLoop(0.14)
    t.expectEqual(allReadCount, allReadBeforeTransient, "LogWatcher cancels transient reload 107 -> 0 -> 107 without firing onAllRead")
    t.expect(!watcher.isAlreadyRead(channelId: "55599", title: "안읽은방", deliveredDate: Date()), "Transient reload 0 does not pollute lastAllReadAt")

    // Genuine 3 -> 0 without reload marker confirms allRead after allReadConfirmDelay (0.08s)
    appendBlock("[2026-12-02 10:00:05.000] [info] CountStore.data :: Set\n3 -> 0\n")
    t.expectEqual(allReadCount, allReadBeforeTransient, "LogWatcher debounces 3 -> 0 before confirmation window elapses")
    drainMainRunLoop(0.14)
    t.expect(allReadCount >= allReadBeforeTransient + 1, "LogWatcher confirmed CountStore drop to 0 triggers onAllRead")

    // Reload-guarded delayed drop: DEEP LINK marker extends delay from 0.08s to 0.22s; recovery at 0.12s cancels allRead
    let allReadBeforeReloadGuard = allReadCount
    appendBlock("[2026-12-02 10:00:06.000] [info] DEEP LINK :: 특정 경로로 URL 로드 중: https://example.dooray.com/messenger/channel/55501?memberId=1\n[2026-12-02 10:00:06.200] [info] CountStore.data :: Set\n107 -> 0\n")
    drainMainRunLoop(0.12)
    t.expectEqual(allReadCount, allReadBeforeReloadGuard, "LogWatcher extends allRead confirmation window during view reload")
    appendBlock("[2026-12-02 10:00:06.320] [info] CountStore.data :: Set\n0 -> 107\n")
    drainMainRunLoop(0.18)
    t.expectEqual(allReadCount, allReadBeforeReloadGuard, "LogWatcher suppresses false allRead when reload restores unread count within extended window")

    // Post-reload TenantDataStore hydration must wait for actual CountStore decrease before emitting onChannelRead
    let readsBeforeHydration = readChannels.count
    appendBlock("[2026-12-02 10:00:06.400] [info] TenantDataStore.data :: Set\n\"44400\" -> \"55508\"\n")
    t.expectEqual(watcher.activeChannelId ?? "", "55508", "Post-reload hydration updates activeChannelId")
    t.expectEqual(readChannels.count, readsBeforeHydration, "Post-reload hydration does not prematurely fire onChannelRead while room may still be unread")
    appendBlock("[2026-12-02 10:00:06.550] [info] CountStore.data :: Set\n107 -> 105\n")
    t.expectEqual(readChannels.count, readsBeforeHydration + 1, "Unread count decrease after reload triggers onChannelRead for hydrated channel")
    t.expectEqual(readChannels.last ?? "", "55508", "Post-reload unread decrease emits onChannelRead for active hydrated channel")
    appendBlock("[2026-12-02 10:00:07.000] [info] TenantDataStore.data :: Set\n\"55508\" -> \"55509\"\n")
    t.expectEqual(readChannels.count, readsBeforeHydration + 2, "Subsequent normal channel switch after hydration emits onChannelRead immediately")
    t.expectEqual(readChannels.last ?? "", "55509", "Subsequent normal channel switch emits new channelId")

    // 4. Rotation (inode change via rename from a newly allocated temp file) & truncation (size shrink)
    let rotatedNext = tempDir + "/log.log.next"
    let longPadding = String(repeating: "a", count: 250)
    let rotatedContent = "[info] # \(longPadding)\n[info] 노티 :: {\"channelId\":\"55502\",\"title\":\"회전방\"}\n"
    try? rotatedContent.write(toFile: rotatedNext, atomically: false, encoding: .utf8)
    _ = rename(rotatedNext, logPath)
    watcher.readIncrementalForTesting(emitEvents: true)
    drainMainRunLoop()
    t.expectEqual(watcher.lookupChannelId(forTitle: "회전방") ?? "", "55502", "LogWatcher detects inode rotation and resets offset cleanly")

    let shrunkContent = "[info] 노티 :: {\"channelId\":\"55503\",\"title\":\"축소방\"}\n"
    if let fh = FileHandle(forWritingAtPath: logPath) {
        try? fh.truncate(atOffset: 0)
        try? fh.write(contentsOf: Data(shrunkContent.utf8))
        try? fh.close()
    }
    watcher.readIncrementalForTesting(emitEvents: true)
    drainMainRunLoop()
    t.expectEqual(watcher.lookupChannelId(forTitle: "축소방") ?? "", "55503", "LogWatcher detects file truncation (size < offset) and resets offset")

    // 5. Startup seeding from YYYY-MM-DD.log rotated daily file
    let seedDir = NSTemporaryDirectory() + "doorayboard-seedtest-\(UUID().uuidString)"
    try? fm.createDirectory(atPath: seedDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: seedDir) }
    let dailyPath = seedDir + "/2026-12-01.log"
    try? "[info] 노티 :: {\"channelId\":\"55509\",\"title\":\"어제대화방\"}\n".write(toFile: dailyPath, atomically: true, encoding: .utf8)
    let seedWatcher = DoorayLogWatcher(logDirPath: seedDir, logFilePath: seedDir + "/log.log")
    seedWatcher.seedForTesting()
    t.expectEqual(seedWatcher.lookupChannelId(forTitle: "어제대화방") ?? "", "55509", "LogWatcher seeds channel mappings from newest YYYY-MM-DD.log")
}

private func testUserNotedWatcher(_ t: TestRunner) {
    let fm = FileManager.default
    let tempDir = NSTemporaryDirectory() + "doorayboard-dbtest-\(UUID().uuidString)"
    let dbPath = tempDir + "/db"
    try? fm.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: tempDir) }

    let now = Date()
    let schemaSQL = """
    CREATE TABLE IF NOT EXISTS app (app_id INTEGER PRIMARY KEY, identifier TEXT);
    CREATE TABLE IF NOT EXISTS record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);
    """

    // 1. Cold start seeds MAX(rec_id)=1 without replaying historical rows
    withTempSQLiteDB(at: dbPath) { db in
        execSQLite(db, schemaSQL)
        execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
        insertTestRecord(db, recId: 1, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "초기방", subtitle: "", body: "과거 메시지"))
    }

    let watcher = UserNotedWatcher(dbDirPath: tempDir)
    var emittedBatches: [[DoorayNotification]] = []
    watcher.onNewNotifications = { batch in emittedBatches.append(batch) }

    watcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    t.expect(watcher.status.isHealthy, "UserNotedWatcher transitions to healthy watching status on valid DB")
    t.expectEqual(emittedBatches.count, 0, "UserNotedWatcher cold start never replays historical notifications")

    // Insert rec_id 2 (corrupt plist) + rec_id 3 (valid plist)
    withTempSQLiteDB(at: dbPath) { db in
        insertTestRecord(db, recId: 2, appId: 1, deliveredDate: now, data: Data("not-a-valid-plist".utf8))
        insertTestRecord(db, recId: 3, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "실시간방", subtitle: "", body: "김개발: 새 알림"))
    }
    watcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    let firstEmitted = emittedBatches.flatMap { $0 }
    t.expectEqual(firstEmitted.count, 1, "UserNotedWatcher skips corrupt record blob and emits valid record")
    t.expectEqual(firstEmitted.first?.title ?? "", "실시간방", "UserNotedWatcher emits expected notification title")
    t.expectEqual(firstEmitted.first?.body ?? "", "김개발: 새 알림", "UserNotedWatcher emits expected notification body")

    emittedBatches.removeAll()
    watcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    t.expectEqual(emittedBatches.count, 0, "UserNotedWatcher advances cursor past highest rec_id (3) without duplicate emits")

    // 2. Compaction reset when MAX(rec_id) < lastSeenRecId
    withTempSQLiteDB(at: dbPath) { db in
        execSQLite(db, "DELETE FROM record WHERE rec_id > 1;")
    }
    watcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    t.expectEqual(emittedBatches.count, 0, "UserNotedWatcher compaction reset sets cursor without replaying old row 1")

    withTempSQLiteDB(at: dbPath) { db in
        insertTestRecord(db, recId: 2, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "복구방", subtitle: "", body: "컴팩션 후 메시지"))
    }
    watcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    let postCompact = emittedBatches.flatMap { $0 }
    t.expectEqual(postCompact.first?.title ?? "", "복구방", "UserNotedWatcher resumes emitting new rows after compaction reset")

    // 3. In-session DB inode recreation (create replacement file before rename so APFS allocates new inode)
    emittedBatches.removeAll()
    let dbNext = tempDir + "/db.next"
    withTempSQLiteDB(at: dbNext) { db in
        execSQLite(db, schemaSQL)
        execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (9, 'com.dooray.messenger');")
        insertTestRecord(db, recId: 1, appId: 9, deliveredDate: now, data: makeNotifPlist(title: "재생성DB방", subtitle: "", body: "인노드 교체 알림"))
    }
    try? fm.removeItem(atPath: dbPath + "-wal")
    try? fm.removeItem(atPath: dbPath + "-shm")
    _ = rename(dbNext, dbPath)
    watcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    let postInode = emittedBatches.flatMap { $0 }
    t.expectEqual(postInode.first?.title ?? "", "재생성DB방", "UserNotedWatcher detects DB inode recreation and immediately emits new notifications")

    // 4. .appNotFound recovery sets shouldEmitOnFirstInit = true so first arrival emits immediately
    let recoveryDir = NSTemporaryDirectory() + "doorayboard-appnotfound-\(UUID().uuidString)"
    let recoveryDB = recoveryDir + "/db"
    try? fm.createDirectory(atPath: recoveryDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: recoveryDir) }

    withTempSQLiteDB(at: recoveryDB) { db in
        execSQLite(db, schemaSQL)
    }
    let recoveryWatcher = UserNotedWatcher(dbDirPath: recoveryDir)
    var recovered: [DoorayNotification] = []
    recoveryWatcher.onNewNotifications = { recovered.append(contentsOf: $0) }

    recoveryWatcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    t.expectEqual(recoveryWatcher.status, .appNotFound, "UserNotedWatcher enters .appNotFound when com.dooray.messenger is absent")

    withTempSQLiteDB(at: recoveryDB) { db in
        execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (7, 'com.dooray.messenger');")
        insertTestRecord(db, recId: 1, appId: 7, deliveredDate: now, data: makeNotifPlist(title: "복구첫알림", subtitle: "", body: "앱 등록 직후"))
    }
    recoveryWatcher.pollOnceForTesting(force: true)
    drainMainRunLoop()
    t.expect(recoveryWatcher.status.isHealthy, "UserNotedWatcher recovers to healthy watching state once app row appears")
    t.expectEqual(recovered.first?.title ?? "", "복구첫알림", "UserNotedWatcher emits first notification immediately after .appNotFound recovery")
}

private func testAttachmentEnricherMatching(_ t: TestRunner) {
    let enricher = DoorayAttachmentEnricher()

    // 1. extractAttachment: standard + extraCount
    let multiLog: [String: Any] = [
        "attachments": [
            [
                "title": "플랫폼개발팀/412: v1.9.0 릴리즈",
                "text": "[@김개발](dooray://1/members/2) 승인 요청\n\n확인 부탁",
                "titleLink": "https://example.dooray.com/project/tasks/412",
                "color": "#ff9f0a",
            ],
            ["title": "두 번째 첨부", "text": "설명"],
            ["fallback": "세 번째 첨부"],
        ],
    ]
    let attMulti = enricher.extractAttachment(from: multiLog)
    t.expectEqual(attMulti?.title ?? "", "플랫폼개발팀/412: v1.9.0 릴리즈", "extractAttachment keeps title")
    t.expectEqual(attMulti?.text ?? "", "@김개발 승인 요청\n\n확인 부탁", "extractAttachment normalizes Dooray mention markup and spacing")
    t.expectEqual(attMulti?.titleLink ?? "", "https://example.dooray.com/project/tasks/412", "extractAttachment keeps titleLink")
    t.expectEqual(attMulti?.colorHex ?? "", "#ff9f0a", "extractAttachment keeps colorHex")
    t.expectEqual(attMulti?.extraCount ?? -1, 2, "extractAttachment counts remaining valid attachments in extraCount")

    // 2. extractAttachment: fields synthesis + pretext promotion + fallback
    let fieldsLog: [String: Any] = [
        "attachments": [
            [
                "pretext": "배포 파이프라인 결과",
                "fields": [
                    ["title": "상태", "value": "성공"],
                    ["title": "", "value": "배포 완료"],
                ],
            ],
        ],
    ]
    let attFields = enricher.extractAttachment(from: fieldsLog)
    t.expectEqual(attFields?.title ?? "", "배포 파이프라인 결과", "extractAttachment promotes pretext to title when text synthesized from fields")
    t.expectEqual(attFields?.text ?? "", "상태: 성공\n배포 완료", "extractAttachment synthesizes fields when text is missing")

    let fallbackLog: [String: Any] = [
        "attachments": [
            ["fallback": "  Jenkins Job #99 passed  "],
        ],
    ]
    t.expectEqual(enricher.extractAttachment(from: fallbackLog)?.text ?? "", "Jenkins Job #99 passed", "extractAttachment uses trimmed fallback when other fields absent")
    t.expect(enricher.extractAttachment(from: ["attachments": [["title": "   ", "text": ""]]]) == nil, "extractAttachment returns nil for whitespace-only attachments")

    // 3. matchAttachment: normalized text within 120s, >120s rejected, 15s time-only fallback rules
    let baseTime = Date()
    let baseMs = baseTime.timeIntervalSince1970 * 1000.0
    let logs: [[String: Any]] = [
        [
            "sentAt": baseMs - 60_000.0,
            "text": "[@김개발](dooray://1/members/2) 프로덕션 배포 확인",
            "attachments": [["title": "배포 승인", "text": "확인 요청"]],
        ],
        [
            "sentAt": baseMs - 4_000.0,
            "text": "",
            "attachments": [["title": "빈 본문 첨부", "text": "타임스탬프 폴백"]],
        ],
        [
            "sentAt": baseMs - 3_000.0,
            "text": "빌드 성공 로그",
            "attachments": [["title": "잘못된 매칭", "text": "이건 붙으면 안 됨"]],
        ],
    ]

    let notifMentionMatch = DoorayNotification(recId: 1, title: "Dooray! News", subtitle: nil, body: "Dooray! News: @김개발 프로덕션 배포 확인", deliveredDate: baseTime, isTest: false)
    t.expectEqual(enricher.matchAttachment(in: logs, for: notifMentionMatch)?.title ?? "", "배포 승인", "matchAttachment matches normalized mention text within ±120s")

    let expiredOnlyLogs: [[String: Any]] = [
        [
            "sentAt": baseMs - 180_000.0,
            "text": "오래된 로그",
            "attachments": [["title": "180초 이전", "text": "만료"]],
        ],
    ]
    let notifTooOld = DoorayNotification(recId: 2, title: "Dooray! News", subtitle: nil, body: "오래된 로그", deliveredDate: baseTime, isTest: false)
    t.expect(enricher.matchAttachment(in: expiredOnlyLogs, for: notifTooOld) == nil, "matchAttachment rejects logs outside ±120s window")

    let notifForEmptyLogText = DoorayNotification(recId: 3, title: "GitHub Bot", subtitle: nil, body: "새 이벤트 알림", deliveredDate: baseTime, isTest: false)
    t.expectEqual(enricher.matchAttachment(in: logs, for: notifForEmptyLogText)?.title ?? "", "빈 본문 첨부", "matchAttachment falls back to <=15s candidate when log text is empty")

    let notifMismatchedNonEmpty = DoorayNotification(recId: 4, title: "GitHub Bot", subtitle: nil, body: "완전히 다른 메시지", deliveredDate: baseTime, isTest: false)
    let onlyNonEmptyLogs: [[String: Any]] = [
        [
            "sentAt": baseMs - 3_000.0,
            "text": "빌드 성공 로그",
            "attachments": [["title": "잘못된 매칭", "text": "이건 붙으면 안 됨"]],
        ],
    ]
    t.expect(enricher.matchAttachment(in: onlyNonEmptyLogs, for: notifMismatchedNonEmpty) == nil, "matchAttachment does not cross-attach when both texts are non-empty and different")

    // 4. Temp Chromium-schema Cookies SQLite DB: .dooray.com SSO parent fallback + exact-tenant priority + cross-domain isolation
    let fm = FileManager.default
    let cookieDir = NSTemporaryDirectory() + "doorayboard-cookietest-\(UUID().uuidString)"
    let cookieDB = cookieDir + "/Cookies"
    try? fm.createDirectory(atPath: cookieDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: cookieDir) }

    withTempSQLiteDB(at: cookieDB) { db in
        execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
        execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'sso-parent-token', 200, 100);")
    }
    let ssoEnricher = DoorayAttachmentEnricher(cookieDBPath: cookieDB)
    t.expectEqual(ssoEnricher.readSessionCookieForTesting(host: "alpha.dooray.com") ?? "", "sso-parent-token", "readSessionCookie matches .dooray.com SSO parent for tenant alpha")
    t.expectEqual(ssoEnricher.readSessionCookieForTesting(host: "beta.dooray.com") ?? "", "sso-parent-token", "readSessionCookie shares .dooray.com SSO parent across dual-domain migration tenant beta")
    t.expect(ssoEnricher.readSessionCookieForTesting(host: "unrelated.example.org") == nil, "readSessionCookie never sends .dooray.com cookie to unrelated domain")
    t.expect(ssoEnricher.readSessionCookieForTesting(host: nil) == nil, "readSessionCookie returns nil for nil host")

    withTempSQLiteDB(at: cookieDB) { db in
        execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.alpha.dooray.com', 'SESSION', 'tenant-exact-token', 150, 100);")
    }
    let freshEnricher = DoorayAttachmentEnricher(cookieDBPath: cookieDB)
    t.expectEqual(freshEnricher.readSessionCookieForTesting(host: "alpha.dooray.com") ?? "", "tenant-exact-token", "readSessionCookie prioritizes exact tenant host_key over newer .dooray.com parent cookie")
    t.expectEqual(freshEnricher.readSessionCookieForTesting(host: "beta.dooray.com") ?? "", "sso-parent-token", "readSessionCookie isolates cache per host and keeps .dooray.com fallback for sibling tenant beta")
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
