import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayBoardCore Baseline")
struct CoreBaselineTests {
    @Test func bannerTagsRequireAnExplicitActionOrStatus() {
        for tag in ["답장 필요", "확인 요청", "승인 요청", "장애 대응", "일정 변경", "완료"] {
            #expect(CardSummaryPolicy.bannerActionTag(" [\(tag)] ") == tag)
        }
        for tag: String? in [nil, "", "빈 문자열", "참고", "일정 공유", "완료 예정", "미정의"] {
            #expect(CardSummaryPolicy.bannerActionTag(tag) == nil)
        }
        #expect(CardSummaryPolicy.sanitizeActionTag("일정 공유") == "일정 공유")
    }

    @Test("Settings preserve legacy keys and defaults")
    func settingsCompatibility() {
        #expect(SettingsKey.fontScalePercent.rawValue == "fontScalePercent")
        #expect(SettingsKey(rawValue: "fontScale") == nil)
        let defaults = SettingsSnapshot()
        #expect(defaults.vipChannelTitles.isEmpty)
        #expect(defaults.privacyModeEnabled == false)
        #expect(defaults.mutedKeywords.isEmpty)
        #expect(defaults.alertSoundName == "Glass")
        #expect(defaults.boardPlacement == .fullScreen)
        #expect(defaults.boardWindowAlwaysOnTop == false)
        #expect(defaults.boardWindowFrame == nil)
    }

    @Test("FontScale clamps to 70...160, snaps to 5% steps, and migrates legacy enum values")
    func fontScalePercentNormalizationAndMigration() {
        #expect(FontScale.minPercent == 70)
        #expect(FontScale.maxPercent == 160)
        #expect(FontScale.stepPercent == 5)
        #expect(FontScale.defaultPercent == 100)

        #expect(FontScale.normalized(100) == 100)
        #expect(FontScale.normalized(40) == 70)
        #expect(FontScale.normalized(500) == 160)
        #expect(FontScale.normalized(72) == 70)
        #expect(FontScale.normalized(73) == 75)
        #expect(FontScale.normalized(158) == 160)
        #expect(FontScale.normalized(87.4) == 85)
        #expect(FontScale.normalized(87.6) == 90)
        #expect(FontScale.normalized(Double.nan) == 100)
        #expect(FontScale.normalized(Double.greatestFiniteMagnitude) == 160)
        #expect(FontScale.normalized(-Double.greatestFiniteMagnitude) == 70)
        #expect(FontScale.normalized(Int.max) == 160)
        #expect(FontScale.normalized(Int.min) == 70)
        #expect(FontScale.stepped(100, by: Int.max) == 160)
        #expect(FontScale.stepped(100, by: Int.min) == 70)

        #expect(FontScale.stepped(100, by: -1) == 95)
        #expect(FontScale.stepped(70, by: -1) == 70)
        #expect(FontScale.stepped(160, by: 1) == 160)
        #expect(FontScale.stepped(83, by: 1) == 90)

        #expect(FontScale.multiplier(forPercent: 70) == 0.7)
        #expect(FontScale.multiplier(forPercent: 160) == 1.6)
        #expect(FontScale.multiplier(forPercent: 999) == 1.6)

        #expect(FontScale.migratedPercent(fromLegacyRawValue: "compact") == 85)
        #expect(FontScale.migratedPercent(fromLegacyRawValue: "normal") == 100)
        #expect(FontScale.migratedPercent(fromLegacyRawValue: "large") == 115)
        #expect(FontScale.migratedPercent(fromLegacyRawValue: "extraLarge") == 130)
        #expect(FontScale.migratedPercent(fromLegacyRawValue: "bogus") == nil)
        #expect(FontScale.accessibilityValue(forPercent: 85) == "글자 크기 85%")

        var settings = SettingsSnapshot()
        #expect(settings.fontScalePercent == 100)
        #expect(settings.fontScaleMultiplier == 1.0)
        settings.fontScalePercent = 61
        #expect(settings.fontScalePercent == 70)
        settings.fontScalePercent = 133
        #expect(settings.fontScalePercent == 135)
        #expect(SettingsSnapshot(fontScalePercent: 200).fontScalePercent == 160)
    }

    @Test("FilterMode.allows and temporary mutedUntilByTitle behave accurately")
    func filterModeAndTemporaryMutes() {
        #expect(FilterMode.priorityAll.allows(.bot))
        #expect(FilterMode.humanOnly.allows(.group))
        #expect(!FilterMode.humanOnly.allows(.bot))
        #expect(FilterMode.dmAndMentionOnly.allows(.dm))
        #expect(!FilterMode.dmAndMentionOnly.allows(.group))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var settings = SettingsSnapshot(
            hiddenChannelTitles: ["영구숨김방"],
            mutedUntilByTitle: [
                "임시뮤트방": now.addingTimeInterval(600),
                "만료뮤트방": now.addingTimeInterval(-10),
            ]
        )
        #expect(settings.isChannelMuted("영구숨김방", at: now))
        #expect(settings.isChannelMuted("임시뮤트방", at: now))
        #expect(!settings.isChannelMuted("만료뮤트방", at: now))
        #expect(settings.activeTemporaryMutes(at: now).map(\.title) == ["임시뮤트방"])

        settings.pruneExpiredTemporaryMutes(at: now)
        #expect(settings.mutedUntilByTitle.count == 1)
        #expect(settings.mutedUntilByTitle["만료뮤트방"] == nil)
    }

    @Test("Only confirmed threads inherit room settings and group by the verified channel")
    func confirmedThreadsUseVerifiedParentAndChannel() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let parent = "개발팀 | 운영"
        let topic = "재시작 일정"
        let title = "\(parent) | \(topic)"
        let identity = ThreadIdentity(channelId: "42", parentRoom: parent, topic: topic)
        let settings = SettingsSnapshot(
            hiddenChannelTitles: [parent],
            mutedUntilByTitle: ["개발팀": now.addingTimeInterval(60)],
            vipChannelTitles: [parent]
        )
        let room = NotificationClassifier.makeNotification(
            recId: 0, title: title, subtitle: nil, body: "확인", deliveredDate: now,
            isTest: false, channelId: "41", rule: MentionRule()
        )
        let thread = NotificationClassifier.makeNotification(
            recId: 0, title: title, subtitle: nil, body: "확인", deliveredDate: now,
            isTest: false, channelId: "42", rule: MentionRule(), thread: identity
        )
        #expect(!room.isThread)
        #expect(room.priority == .group)
        #expect(!settings.isChannelMuted(room.title, at: now, thread: room.thread))
        #expect(!settings.isVIPChannel(title: room.title, thread: room.thread))
        #expect(ChannelTitleMatcher.displayTitle(room.title) == title)
        #expect(ChannelTitleMatcher.displayTitle(room.title, hidingThreadTopic: true) == "개발팀")
        #expect(thread.threadComponents?.parentRoom == parent)
        #expect(thread.threadComponents?.threadTopic == topic)
        #expect(settings.isChannelMuted(thread.title, at: now, thread: thread.thread))
        #expect(settings.isVIPChannel(title: thread.title, thread: thread.thread))
        #expect(ChannelTitleMatcher.displayTitle(thread.title, hidingThreadTopic: true, thread: identity) == parent)
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: title, targetTitle: "개발팀", thread: identity))

        let sameThreadNewTitle = DoorayNotification(
            recId: 0, title: "변경된 제목", subtitle: nil, body: "다음 답글",
            deliveredDate: now, isTest: false, channelId: "42", thread: identity
        )
        let otherThread = DoorayNotification(
            recId: 0, title: title, subtitle: nil, body: "다른 답글",
            deliveredDate: now, isTest: false, channelId: "43",
            thread: ThreadIdentity(channelId: "43", parentRoom: parent, topic: topic)
        )
        let snapshot = BoardSnapshot(cards: [
            ChannelCard(channelId: "42", title: title, messages: [thread]),
        ])
        #expect(snapshot.isRoomVisible(for: sameThreadNewTitle))
        #expect(!snapshot.isRoomVisible(for: otherThread))
        #expect(!snapshot.isRoomVisible(for: room))

        let shortened = String(repeating: "가", count: 60) + "…"
        let full = String(repeating: "가", count: 70)
        let shortenedIdentity = ThreadIdentity(channelId: "43", parentRoom: parent, topic: shortened)
        #expect(ChannelTitleMatcher.matchesRoomOrParent(
            candidateTitle: "\(parent) | \(shortened)", targetTitle: "\(parent) | \(full)", thread: shortenedIdentity
        ))
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(
            candidateTitle: "\(parent) | \(shortened)", targetTitle: "\(parent) | \(full)"
        ))
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: "개발 | 공지…", targetTitle: "개발 | 공지"))

        let os = DoorayNotification(
            recId: 7, title: "\(parent) | \(full)", subtitle: nil, body: "확인",
            deliveredDate: now, isTest: false
        )
        let reply = DoorayNotification(
            recId: 0, title: "\(parent) | \(shortened)", subtitle: nil, body: "확인", sender: "김 테스트",
            deliveredDate: now, isTest: false, channelId: "43", thread: shortenedIdentity, channelSeq: 9
        )
        #expect(os.matchesDelivery(of: reply, within: 5))
        #expect(reply.matchesDelivery(of: os, within: 5))
        #expect(!reply.isSameBannerConversation(as: os))
    }

    @Test("Delivery matching does not collapse distinct messages with shared content")
    func deliveryMatchingUsesConversationSourceAndFullContent() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func message(
            _ body: String, rec: Int64 = 0, channel: String? = "42", sender: String? = "김 테스트",
            offset: TimeInterval = 0, log: String? = nil, seq: Int64? = nil
        ) -> DoorayNotification {
            DoorayNotification(
                recId: rec, title: "테스트방", subtitle: nil, body: body, sender: sender,
                deliveredDate: now.addingTimeInterval(offset), isTest: false, channelId: channel,
                channelLogId: log, channelSeq: seq
            )
        }

        let os = message("확인", rec: 1)
        let log = message("확인", sender: " 김  테스트 ", offset: 5, log: "100", seq: 5)
        #expect(os.hasSameDeliveryIdentity(as: os))
        #expect(os.hasSameDeliveryIdentity(as: message("edited", rec: 1)))
        #expect(!os.hasSameDeliveryIdentity(as: message("확인", rec: 2)))
        #expect(!os.hasSameDeliveryIdentity(as: log))
        #expect(!log.hasSameDeliveryIdentity(as: os))
        #expect(log.hasSameDeliveryIdentity(as: message("edited", seq: 5)))
        #expect(log.hasSameDeliveryIdentity(as: message("edited", log: "100")))
        #expect(!log.hasSameDeliveryIdentity(as: message("확인", channel: "43", seq: 5)))
        #expect(!log.hasSameDeliveryIdentity(as: message("확인", log: "101", seq: 5)))
        #expect(!log.hasSameDeliveryIdentity(as: message("확인", log: "100", seq: 6)))
        #expect(os.matchesDelivery(of: log, within: 5))
        #expect(log.matchesDelivery(of: os, within: 5))
        #expect(!os.matchesDelivery(of: message("확인 부탁드립니다"), within: 5))
        #expect(!os.matchesDelivery(of: message("확인", sender: "박 테스트"), within: 5))
        #expect(!os.matchesDelivery(of: message("확인", channel: "43"), within: 5))
        #expect(!os.matchesDelivery(of: message("확인", offset: 5.01), within: 5))
        #expect(!os.matchesDelivery(of: message("확인", rec: 2), within: 5))
        #expect(!message("", rec: 1).matchesDelivery(of: message(""), within: 5))
        #expect(message("사진을 보냈습니다.", rec: 1).matchesDelivery(of: message("[사진] a.png"), within: 5))
        #expect(!message("[사진] b.png", rec: 1).matchesDelivery(of: message("[사진] a.png"), within: 5))
        #expect(message("파일을 보냈습니다.", rec: 1).matchesDelivery(of: message("[파일] report.pdf"), within: 5))
        #expect(log.matchesDelivery(of: message("정리된 다른 본문", log: "100", seq: 5), within: 5))
        #expect(log.matchesDelivery(of: message("확인", seq: 5), within: 5))
        #expect(!log.matchesDelivery(of: message("확인", log: "101", seq: 5), within: 5))
        #expect(!log.matchesDelivery(of: message("확인", seq: 6), within: 5))
        #expect(!log.matchesDelivery(of: message("확인", channel: nil, log: "100", seq: 5), within: 5))

        let alreadyMerged = message("확인", rec: 1, log: "100", seq: 5)
        #expect(alreadyMerged.matchesDelivery(of: log, within: 5))
        #expect(!alreadyMerged.matchesDelivery(of: message("확인", log: "101", seq: 6), within: 5))
        #expect(!alreadyMerged.matchesDelivery(of: message("확인"), within: 5))
    }

    @Test("A generic upload notification cannot claim one of two nearby attachments by time alone")
    func ambiguousAttachmentDelivery() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func item(_ text: String, _ seq: Int64?, rec: Int64 = 0, offset: Double = 0) -> DoorayNotification {
            DoorayNotification(recId: rec, title: "공유", subtitle: nil, body: text, sender: "김개발",
                               deliveredDate: now.addingTimeInterval(offset), isTest: false, channelId: "42", channelSeq: seq)
        }
        for (prefix, phrase) in [("[사진]", "이미지를 전송했습니다."), ("[파일]", "파일을 보냈습니다.")] {
            let a = item("\(prefix) a", 1, offset: -1.5)
            let b = item("\(prefix) b", 2, offset: -0.1)
            let os = item(phrase, nil, rec: 1)
            #expect(os.matchingDeliveryIndex(in: [a, b]) == nil)
            #expect(os.matchingDeliveryIndex(in: [b, a]) == nil)
            #expect(os.matchingDeliveryIndex(in: [a]) == 0)
            #expect(item("\(prefix) a", nil, rec: 1).matchingDeliveryIndex(in: [b, a]) == 1)
            #expect(a.matchingDeliveryIndex(in: [os, item(phrase, nil, rec: 2, offset: -1.4)]) == nil)
            #expect(a.matchingDeliveryIndex(in: [os, item("\(prefix) a", nil, rec: 2)]) == 1)
            #expect(item(phrase, 1, rec: 2).matchingDeliveryIndex(in: [b, a]) == 1)
        }
    }

    @Test("Legacy fullScreen displayStyle maps cleanly to dedicatedBoard")
    func legacyDisplayModeCompatibility() {
        #expect(DisplayMode.fromStoredRawValue("fullScreen") == .dedicatedBoard)
        #expect(DisplayMode.fromStoredRawValue("banner") == .banner)
        #expect(DisplayMode.fromStoredRawValue(nil) == .dedicatedBoard)
        #expect(DisplayMode.fromStoredRawValue("unknown") == .dedicatedBoard)
    }

    @Test("DoorayColorParser handles named colors, hex codes, and fallback")
    func colorParser() {
        let red = DoorayColorParser.parse("danger")
        #expect(red == DoorayColorParser.parse("red"))
        #expect(red.red == 1.0)

        let hex = DoorayColorParser.parse("#ff9f0a")
        #expect(abs(hex.red - 1.0) < 0.001)
        #expect(abs(hex.green - (159.0 / 255.0)) < 0.001)
        #expect(abs(hex.blue - (10.0 / 255.0)) < 0.001)

        #expect(DoorayColorParser.parse("invalid") == DoorayColorParser.defaultAccent)
        #expect(DoorayColorParser.parse(nil) == DoorayColorParser.defaultAccent)
    }

    @Test(
        "MotionPolicy reduces motion when Reduce Motion or Low Power Mode is active",
        arguments: [
            (false, false, false),
            (true, false, true),
            (false, true, true),
            (true, true, true),
        ]
    )
    func motionPolicyMatrix(reduceMotion: Bool, lowPower: Bool, expected: Bool) {
        let input = AccessibilityMotionInput(reduceMotion: reduceMotion, lowPowerMode: lowPower)
        #expect(MotionPolicy.shouldReduceMotion(input: input) == expected)
    }

    @Test("ScreenMatcher uses ID and name together, or exact then partial name without an ID")
    func screenMatcherPriority() {
        let rect = DisplayRect(x: 0, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayId: 10, name: "DELL U2723QE", frame: rect, visibleFrame: rect, isPrimary: true),
            DisplayDescriptor(displayId: 20, name: "DELL U2723QE", frame: rect, visibleFrame: rect, isPrimary: false),
            DisplayDescriptor(displayId: 30, name: "TYPE-C", frame: rect, visibleFrame: rect, isPrimary: false),
        ]

        let idMatched = ScreenMatcher.resolveTargetDisplay(named: "DELL U2723QE", preferredDisplayId: 20, in: displays)
        #expect(idMatched?.displayId == 20)

        let exactMatched = ScreenMatcher.resolveTargetDisplay(named: "DELL U2723QE", preferredDisplayId: nil, in: displays)
        #expect(exactMatched?.displayId == 10)

        let partialMatched = ScreenMatcher.resolveTargetDisplay(named: "type-c", preferredDisplayId: nil, in: displays)
        #expect(partialMatched?.displayId == 30)

        #expect(ScreenMatcher.resolveTargetDisplay(named: "Missing", preferredDisplayId: nil, in: displays) == nil)
        #expect(ScreenMatcher.defaultDisplayName(from: displays) == "DELL U2723QE")
    }

    @Test(arguments: [nil, "External", "Desk external"] as [String?])
    func screenMatcherRejectsConflictingSavedIdentity(otherDisplayName: String?) {
        let rect = DisplayRect(x: 0, y: 0, width: 1920, height: 1080)
        let reusedID = DisplayDescriptor(displayId: 20, name: "Studio", frame: rect, visibleFrame: rect, isPrimary: false)
        var displays = [reusedID]
        if let otherDisplayName {
            displays.append(DisplayDescriptor(
                displayId: 10, name: otherDisplayName, frame: rect, visibleFrame: rect, isPrimary: true
            ))
        }

        #expect(ScreenMatcher.resolveTargetDisplay(named: "External", preferredDisplayId: 20, in: displays) == nil)
    }

    @Test(arguments: [
        ("External Pro", "External", false),
        ("External", "External (Studio)", false),
        ("External", "External (1) Pro", false),
        ("External", "", false),
        ("External (12)", "External", true),
        ("DELL (2)", "DELL (3)", true),
        ("DELL (2)", "DELL Pro (3)", false),
        ("DELL (2)", "DELL (03)", false),
        ("DELL (2)", "DELL (3) Pro", false),
        ("DELL (2)", "DELL (3)\n", false),
    ])
    func screenMatcherRequiresExactNameOrNumberedSuffix(saved: String, current: String, matches: Bool) {
        let rect = DisplayRect(x: 0, y: 0, width: 1920, height: 1080)
        let previous = DisplayDescriptor(displayId: 20, name: saved, frame: rect, visibleFrame: rect, isPrimary: false)
        let candidate = DisplayDescriptor(displayId: 20, name: current, frame: rect, visibleFrame: rect, isPrimary: false)

        #expect(ScreenMatcher.resolveTargetDisplay(named: saved, preferredDisplayId: 20, in: [candidate])
                == (matches ? candidate : nil))
        #expect(BoardWindowGeometry.isSameDisplay(previous, candidate) == matches)
    }

    @Test(arguments: [
        // (connected ID, connected UUID, expected match)
        (4, "monitor-a", true),
        (3, "monitor-b", false),
        (4, "monitor-b", false),
        (3, nil, true),
        (4, nil, false),
    ] as [(UInt32, String?, Bool)])
    func screenMatcherFollowsSavedMonitorAcrossReconnect(id: UInt32, uuid: String?, matches: Bool) {
        let rect = DisplayRect(x: 0, y: 0, width: 960, height: 540)
        let primary = DisplayDescriptor(
            displayId: 1, name: "DELL (2)", frame: rect, visibleFrame: rect, isPrimary: true, uuid: "monitor-primary"
        )
        let connected = DisplayDescriptor(
            displayId: id, name: "DELL (3)", frame: rect, visibleFrame: rect, isPrimary: false, uuid: uuid
        )

        let previous = DisplayDescriptor(
            displayId: 3, name: "DELL (2)", frame: rect, visibleFrame: rect, isPrimary: false, uuid: "monitor-a"
        )
        #expect(ScreenMatcher.resolveTargetDisplay(
            named: previous.name, preferredDisplayId: previous.displayId, preferredDisplayUUID: previous.uuid,
            in: [primary, connected]
        ) == (matches ? connected : nil))
        #expect(BoardWindowGeometry.isSameDisplay(previous, connected) == matches)
        #expect(BoardWindowGeometry.isSameDisplay(connected, previous) == matches)
    }

    @Test("SettingsSnapshot pause state and quiet overrides advance deterministically with FakeClock")
    func deterministicPauseAndQuietHours() throws {
        let cal = FakeCalendar().calendar
        // Wednesday 2026-12-02 10:00 KST
        let wedMorning = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10, minute: 0)))
        let clock = FakeClock(initialDate: wedMorning)

        var settings = SettingsSnapshot(
            quietHoursOption: .weekdays9to18,
            syncWithMacOSFocus: true,
            isMacOSFocusActive: false
        )
        #expect(settings.pauseState(at: clock.now(), calendar: cal) == .active)
        #expect(!settings.isEffectivelyPaused(at: clock.now(), calendar: cal))

        // Timed pause expires deterministically when FakeClock advances
        settings.pausedUntil = clock.now().addingTimeInterval(600)
        #expect(settings.isEffectivelyPaused(at: clock.now(), calendar: cal))
        #expect(settings.pauseStatusText(at: clock.now(), calendar: cal) == "⏸ 10:10까지 일시정지")

        clock.advance(by: 601)
        #expect(!settings.isEffectivelyPaused(at: clock.now(), calendar: cal))
        #expect(settings.hasExpiredPauseTimer(at: clock.now()))

        // Quiet hours after 18:00, and separate focusSyncOverrideUntil isolation
        let wedEvening = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 19, minute: 0)))
        clock.set(wedEvening)
        #expect(settings.pauseState(at: clock.now(), calendar: cal) == .quietHoursPaused)

        settings.isMacOSFocusActive = true
        #expect(settings.pauseState(at: clock.now(), calendar: cal) == .focusSyncPaused)

        settings.resumeFromPause(at: clock.now(), calendar: cal)
        #expect(settings.quietHoursOverrideUntil != nil)
        #expect(settings.focusSyncOverrideUntil != nil)
        #expect(settings.pauseState(at: clock.now(), calendar: cal) == .active)
    }

    @Test("BoardEngine coordinates FakeClock, InMemorySettingsStore, and FakeScheduler")
    func boardEngineBaseline() {
        let clock = FakeClock()
        let cal = FakeCalendar()
        let store = InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true))
        let scheduler = FakeScheduler(clock: clock)
        let engine = BoardEngine(clock: clock, calendar: cal, settingsStore: store, scheduler: scheduler)

        let statusEffects = engine.updateWatcherStatus(.watching(appId: 59, lastRecId: 100))
        #expect(statusEffects.count == 1)
        #expect(engine.snapshot.watcherStatus == .watching(appId: 59, lastRecId: 100))

        let bot = DoorayNotification(
            recId: 1,
            title: "GitHub Actions",
            subtitle: nil,
            body: "build passed",
            sender: "GitHub Bot",
            cleanBody: "build passed",
            priority: .bot,
            deliveredDate: clock.now(),
            isTest: false,
            channelId: "100"
        )
        let dm = DoorayNotification(
            recId: 2,
            title: "이디자인",
            subtitle: nil,
            body: "DM 확인",
            sender: nil,
            cleanBody: "DM 확인",
            priority: .dm,
            deliveredDate: clock.now().addingTimeInterval(1),
            isTest: false,
            channelId: "200"
        )
        let batchEffects = engine.showBatch([bot, dm], bypassFilter: false)
        #expect(engine.snapshot.cards.count == 2)
        #expect(engine.snapshot.cards.first?.title == "이디자인")
        #expect(batchEffects.contains(.notifyActiveCountChanged(2)))

        let switchEffects = engine.switchDisplayMode()
        #expect(engine.snapshot.displayMode == .banner)
        #expect(!switchEffects.isEmpty)
        #expect(store.load().displayMode == .banner)
    }

    @Test("LoginItemPolicy validates bundle locations and renders all menu states")
    func loginItemPolicyAndMenuStates() {
        let home = "/Users/tester"
        #expect(LoginItemPolicy.validateBundlePath("/Applications/DoorayBoard.app", homeDirectory: home) == .eligible)
        #expect(LoginItemPolicy.validateBundlePath("\(home)/Applications/DoorayBoard.app", homeDirectory: home) == .eligible)
        #expect(LoginItemPolicy.validateBundlePath("/private/var/folders/xx/T/AppTranslocation/ABC/d/DoorayBoard.app", homeDirectory: home) == .translocated)
        #expect(LoginItemPolicy.validateBundlePath("/Volumes/DoorayBoard/DoorayBoard.app", homeDirectory: home) == .mountedVolume)
        #expect(LoginItemPolicy.validateBundlePath("\(home)/Downloads/DoorayBoard.app", homeDirectory: home) == .outsideApplications)
        #expect(LoginItemPolicy.validateBundlePath("/tmp/DoorayBoard", homeDirectory: home) == .notAppBundle)

        let enabledState = LoginItemPolicy.menuState(status: .enabled, location: .eligible, hasLegacyStartupConfiguration: false)
        #expect(enabledState.isChecked)
        #expect(!enabledState.isMixed)
        #expect(enabledState.title == "로그인 시 자동 시작")

        let approvalState = LoginItemPolicy.menuState(status: .requiresApproval, location: .eligible, hasLegacyStartupConfiguration: false)
        #expect(!approvalState.isChecked)
        #expect(approvalState.isMixed)
        #expect(approvalState.title.contains("승인 필요"))

        let dmgBlocked = LoginItemPolicy.menuState(status: .notRegistered, location: .mountedVolume, hasLegacyStartupConfiguration: false)
        #expect(!dmgBlocked.isChecked)
        #expect(dmgBlocked.isEnabled)
        #expect(dmgBlocked.title.contains("/Applications 이동 필요"))

        let legacyConfigured = LoginItemPolicy.menuState(status: .notRegistered, location: .eligible, hasLegacyStartupConfiguration: true)
        #expect(legacyConfigured.isChecked)
        #expect(legacyConfigured.title.contains("LaunchAgent 설정 있음"))
        #expect(legacyConfigured.toolTip.contains("등록·실행 상태는 확인하지 않았습니다"))

        let offState = LoginItemPolicy.menuState(status: .notRegistered, location: .eligible, hasLegacyStartupConfiguration: false)
        #expect(!offState.isChecked)
        #expect(!offState.isMixed)
        #expect(offState.title == "로그인 시 자동 시작")
    }

    @Test(arguments: ["canonical only", "canonical first", "extra first"])
    func appUpdatePolicySelectsCanonicalPublishedDMG(assetOrder: String) throws {
        let canonical = "DoorayBoard-1.15.0-universal.dmg"
        let extra = "DoorayBoard-1.15.0-preview-universal.dmg"
        let checksum = "SHA256SUMS.txt"
        let releaseURL = "https://github.com/DdangJin/dooray-board/releases"
        let downloadURL = "\(releaseURL)/download/v1.15.0"
        let dmgs: [String]
        switch assetOrder {
        case "canonical only": dmgs = [canonical]
        case "canonical first": dmgs = [canonical, extra]
        default: dmgs = [extra, canonical]
        }
        let assets = (dmgs + [checksum]).map { name in
            """
            {"name":"\(name)","browser_download_url":"\(downloadURL)/\(name)"}
            """
        }.joined(separator: ",")
        let json = """
        {
          "tag_name": "v1.15.0",
          "html_url": "\(releaseURL)/tag/v1.15.0",
          "assets": [\(assets)]
        }
        """
        let release = try #require(
            AppUpdatePolicy.parseLatestReleaseJSON(Data(json.utf8), currentVersion: "1.14.0")
        )
        let selected = try #require(release.dmgFilename)
        let hash = String(repeating: "a", count: 64)
        let sums = "\(hash)  \(canonical)\n"
        #expect(release.sha256SumsURL?.absoluteString == "\(downloadURL)/\(checksum)")
        #expect(selected == canonical)
        #expect(release.dmgDownloadURL?.absoluteString == "\(downloadURL)/\(canonical)")
        #expect(AppUpdatePolicy.parseExpectedSHA256(from: sums, filename: selected) == hash)
    }

    @Test("AppUpdatePolicy parses SemVer, validates GitHub Releases JSON/SHA-256, and checks installation eligibility")
    func appUpdatePolicyParsingAndValidation() {
        #expect(SemanticVersion(parsing: "v1.12.0") == SemanticVersion(major: 1, minor: 12, patch: 0))
        #expect(SemanticVersion(parsing: "1.12") == SemanticVersion(major: 1, minor: 12, patch: 0))
        #expect(SemanticVersion(parsing: "v1.12.0-beta.1")! > SemanticVersion(parsing: "1.11.9")!)
        #expect(AppUpdatePolicy.isNewer(remoteVersion: "v1.12.0", currentVersion: "1.11.0"))
        #expect(!AppUpdatePolicy.isNewer(remoteVersion: "v1.11.0", currentVersion: "1.11.0"))
        #expect(!AppUpdatePolicy.isNewer(remoteVersion: "v1.10.9", currentVersion: "1.11.0"))

        let newerJSON = """
        {
          "tag_name": "v1.12.0",
          "html_url": "https://github.com/DdangJin/dooray-board/releases/tag/v1.12.0",
          "body": "릴리즈 노트",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "DoorayBoard-1.12.0-arm64.dmg",
              "browser_download_url": "https://github.com/DdangJin/dooray-board/releases/download/v1.12.0/DoorayBoard-1.12.0-arm64.dmg"
            },
            {
              "name": "DoorayBoard-1.12.0-universal.dmg",
              "browser_download_url": "https://github.com/DdangJin/dooray-board/releases/download/v1.12.0/DoorayBoard-1.12.0-universal.dmg"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/DdangJin/dooray-board/releases/download/v1.12.0/SHA256SUMS.txt"
            }
          ]
        }
        """
        let parsed = AppUpdatePolicy.parseLatestReleaseJSON(Data(newerJSON.utf8), currentVersion: "1.11.0")
        #expect(parsed?.version == "1.12.0")
        #expect(parsed?.dmgFilename == "DoorayBoard-1.12.0-universal.dmg")
        #expect(parsed?.sha256SumsURL?.lastPathComponent == "SHA256SUMS.txt")

        // Equal or prerelease or untrusted host -> nil
        #expect(AppUpdatePolicy.parseLatestReleaseJSON(Data(newerJSON.utf8), currentVersion: "1.12.0") == nil)
        let untrustedJSON = newerJSON.replacingOccurrences(of: "https://github.com", with: "https://evil.example.invalid")
        #expect(AppUpdatePolicy.parseLatestReleaseJSON(Data(untrustedJSON.utf8), currentVersion: "1.11.0") == nil)

        let sums = """
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  DoorayBoard-1.12.0-arm64.dmg
        0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF  DoorayBoard-1.12.0-universal.dmg
        """
        #expect(
            AppUpdatePolicy.parseExpectedSHA256(from: sums, filename: "DoorayBoard-1.12.0-universal.dmg")
                == "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        )
        #expect(AppUpdatePolicy.parseExpectedSHA256(from: "not-a-hash  DoorayBoard-1.12.0-universal.dmg", filename: "DoorayBoard-1.12.0-universal.dmg") == nil)

        let home = "/Users/tester"
        for directory in ["/Applications", "\(home)/Applications"] {
            let bundle = "\(directory)/DoorayBoard.app"
            #expect(AppUpdatePolicy.inPlaceInstallRefusal(bundlePath: bundle, homeDirectory: home) { $0 == directory } == nil)
            #expect(AppUpdatePolicy.inPlaceInstallRefusal(bundlePath: bundle, homeDirectory: home) { _ in false } == .unwritableInstallDirectory)
        }
        let mounted = "/Volumes/DoorayBoard/DoorayBoard.app"
        #expect(AppUpdatePolicy.inPlaceInstallRefusal(bundlePath: mounted, homeDirectory: home) { _ in true } == .notEligibleBundlePath)
        #expect(AppUpdatePolicy.inPlaceInstallRefusal(bundlePath: mounted, homeDirectory: home) { _ in false } == .notEligibleBundlePath)
        #expect(AppUpdatePolicy.isAdHocSignature(codesignOutput: "Signature=adhoc\nCDHash=..."))
        #expect(!AppUpdatePolicy.isAdHocSignature(codesignOutput: "Authority=Developer ID Application"))

        // Step 1: Prerelease ordering & ./ checksum prefix
        #expect(SemanticVersion(parsing: "1.11.0-rc1")! < SemanticVersion(parsing: "1.11.0")!)
        let dotSlashSums = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF  ./DoorayBoard-1.12.0-universal.dmg"
        #expect(
            AppUpdatePolicy.parseExpectedSHA256(from: dotSlashSums, filename: "DoorayBoard-1.12.0-universal.dmg")
                == "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        )

        // Step 1: ScreenMatcher resolves renamed duplicate monitor by preferredDisplayId
        let renamedMonitors = [
            DisplayDescriptor(displayId: 10, name: "DELL U2723QE", frame: DisplayRect(x: 0, y: 0, width: 1920, height: 1080), visibleFrame: DisplayRect(x: 0, y: 0, width: 1920, height: 1055), isPrimary: true),
            DisplayDescriptor(displayId: 20, name: "DELL U2723QE (1)", frame: DisplayRect(x: 1920, y: 0, width: 1920, height: 1080), visibleFrame: DisplayRect(x: 1920, y: 0, width: 1920, height: 1055), isPrimary: false),
        ]
        #expect(ScreenMatcher.resolveTargetDisplay(named: "DELL U2723QE", preferredDisplayId: 20, in: renamedMonitors)?.displayId == 20)
    }
}
