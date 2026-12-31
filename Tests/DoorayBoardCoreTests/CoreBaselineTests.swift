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

    @Test("Settings use percent sizes and dedicated board defaults")
    func settingsDefaults() {
        #expect(SettingsKey.fontScalePercent.rawValue == "fontScalePercent")
        #expect(SettingsKey(rawValue: "fontScale") == nil)
        let defaults = SettingsSnapshot()
        #expect(defaults.vipChannelIds.isEmpty)
        #expect(defaults.privacyModeEnabled == false)
        #expect(defaults.mutedKeywords.isEmpty)
        #expect(defaults.alertSoundName == "Glass")
        #expect(defaults.boardPlacement == .fullScreen)
        #expect(defaults.boardWindowAlwaysOnTop == false)
        #expect(defaults.boardWindowFrame == nil)
    }

    @Test("FontScale limits sizes to 70...160 and snaps to 5% steps")
    func fontScalePercentNormalization() {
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

    @Test("Room mute expiry is independent of the room's title")
    func filterModeAndTemporaryMutes() {
        #expect(FilterMode.priorityAll.allows(.bot))
        #expect(FilterMode.humanOnly.allows(.group))
        #expect(!FilterMode.humanOnly.allows(.bot))
        #expect(FilterMode.dmAndMentionOnly.allows(.dm))
        #expect(!FilterMode.dmAndMentionOnly.allows(.group))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func message(_ id: String) -> DoorayNotification {
            RoomRuleFixture.scoped(DoorayNotification(title: "Same room label", subtitle: nil, body: "A message",
                                                      deliveredDate: now, isTest: false, channelId: id))
        }
        var settings = SettingsSnapshot(
            hiddenChannelIds: [RoomRuleFixture.key("1")],
            mutedUntilByChannelId: [RoomRuleFixture.key("2"): now.addingTimeInterval(600), RoomRuleFixture.key("3"): now]
        )
        #expect(settings.isChannelMuted(message("1"), at: now))
        #expect(settings.isChannelMuted(message("2"), at: now))
        #expect(!settings.isChannelMuted(message("3"), at: now))
        #expect(settings.activeTemporaryMuteCount(at: now) == 1)

        settings.pruneExpiredTemporaryMutes(at: now)
        #expect(settings.mutedUntilByChannelId == [RoomRuleFixture.key("2"): now.addingTimeInterval(600)])
    }

    @Test("Room rules do not cross accounts even when the room number and title coincide")
    func roomRulesSeparateSameTenantAccounts() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let firstAccount = String(repeating: "a", count: 64)
        let secondAccount = String(repeating: "b", count: 64)
        let tenant = String(repeating: "c", count: 64)
        let firstKey = RoomRuleTarget.accountKey("42", accountDiscriminator: firstAccount)

        var first = DoorayNotification(title: "Same room label", subtitle: nil, body: "Message",
                                       deliveredDate: now, isTest: false, channelId: "42")
        first.tenantHost = "rooms.example.invalid"
        first.accountDiscriminator = firstAccount
        var second = first
        second.accountDiscriminator = secondAccount

        var settings = SettingsSnapshot(hiddenChannelIds: ["42"], vipChannelIds: [firstKey, "42"])
        #expect(!settings.isChannelMuted(first, at: now))
        #expect(!settings.isChannelMuted(second, at: now))
        #expect(settings.isVIPChannel(first))
        #expect(!settings.isVIPChannel(second))

        settings.hiddenChannelIds = [firstKey]
        #expect(settings.isChannelMuted(first, at: now))
        #expect(!settings.isChannelMuted(second, at: now))

        let tenantKey = "\(tenant)/42"
        settings.hiddenChannelIds = [tenantKey]
        settings.vipChannelIds = [tenantKey]
        #expect(!settings.isVIPChannel(first))
        #expect(!settings.hasExplicitVIPRule(second))
        #expect(!settings.isChannelMuted(first, at: now))
        #expect(!settings.isChannelMuted(second, at: now))
        #expect(RoomRuleTarget(key: tenantKey) == nil)
        #expect(RoomRuleTarget(key: "42") == nil)
        let unowned = DoorayNotification(title: "Same room label", subtitle: nil, body: "Message",
                                         deliveredDate: now, isTest: false, channelId: "42")
        #expect(unowned.roomRuleKey == nil)
    }

    @Test("A rule cannot be made from a title or a partial account key",
          arguments: ["", "Team", "a/42", "a//42", "a/" + String(repeating: "a", count: 64) + "/42/3", "４２"])
    func rejectsInvalidRoomTargets(key: String) {
        #expect(RoomRuleTarget(key: key) == nil)
    }

    @Test("Only confirmed threads inherit room settings and group by the verified channel")
    func confirmedThreadsUseVerifiedParentAndChannel() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let parent = "개발팀 | 운영"
        let topic = "재시작 일정"
        let title = "\(parent) | \(topic)"
        let identity = ThreadIdentity(channelId: "42", parentChannelId: "40", parentRoom: parent, topic: topic)
        let key = RoomRuleFixture.key("40")
        let settings = SettingsSnapshot(hiddenChannelIds: [key], vipChannelIds: [key])
        let room = RoomRuleFixture.scoped(NotificationClassifier.makeNotification(
            title: title, subtitle: nil, body: "확인", deliveredDate: now,
            isTest: false, channelId: "41", rule: MentionRule(), channelSeq: 1
        ))
        let thread = RoomRuleFixture.scoped(NotificationClassifier.makeNotification(
            title: title, subtitle: nil, body: "확인", deliveredDate: now,
            isTest: false, channelId: "42", rule: MentionRule(), thread: identity, channelSeq: 1
        ))
        #expect(!room.isThread)
        #expect(room.priority == .group)
        #expect(!settings.isChannelMuted(room, at: now))
        #expect(!settings.isVIPChannel(room))
        #expect(ChannelTitleFormatter.displayTitle(room.title) == title)
        #expect(ChannelTitleFormatter.displayTitle(room.title, hidingThreadTopic: true) == title)
        #expect(thread.threadComponents?.parentRoom == parent)
        #expect(thread.threadComponents?.threadTopic == topic)
        #expect(settings.isChannelMuted(thread, at: now))
        #expect(settings.isVIPChannel(thread))
        #expect(!settings.hasExplicitVIPRule(thread))
        #expect(ChannelTitleFormatter.displayTitle(thread.title, hidingThreadTopic: true, thread: identity) == parent)

        let sameThreadNewTitle = RoomRuleFixture.scoped(DoorayNotification(
            title: "변경된 제목", subtitle: nil, body: "다음 답글",
            deliveredDate: now, isTest: false, channelId: "42", thread: identity, channelSeq: 2
        ))
        let otherThread = RoomRuleFixture.scoped(DoorayNotification(
            title: title, subtitle: nil, body: "다른 답글",
            deliveredDate: now, isTest: false, channelId: "43",
            thread: ThreadIdentity(channelId: "43", parentRoom: parent, topic: topic), channelSeq: 1
        ))
        let snapshot = BoardSnapshot(cards: [
            ChannelCard(channelId: "42", title: title, messages: [thread]),
        ])
        #expect(snapshot.isRoomVisible(for: sameThreadNewTitle))
        #expect(!snapshot.isRoomVisible(for: otherThread))
        #expect(!snapshot.isRoomVisible(for: room))

        #expect(!settings.isChannelMuted(otherThread, at: now))
        #expect(!settings.isVIPChannel(otherThread))
    }

    @Test("The same message is the same room and sequence for the same account, whatever its text")
    func sameMessageUsesRoomSequenceAndAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func message(
            _ body: String = "확인", channel: String = "42", seq: Int64 = 5, host: String = "board.example.invalid",
            account: UInt64 = 1, offset: TimeInterval = 0, isTest: Bool = false
        ) -> DoorayNotification {
            var item = DoorayNotification(
                title: "테스트방", subtitle: nil, body: body, sender: "김 테스트",
                deliveredDate: now.addingTimeInterval(offset), isTest: isTest, channelId: channel, channelSeq: seq
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = account
            return item
        }

        let original = message()
        #expect(original.isSameMessage(as: original))
        #expect(original.isSameMessage(as: message("수정된 본문", offset: 60)))
        #expect(!original.isSameMessage(as: message(seq: 6)))
        #expect(!original.isSameMessage(as: message(channel: "43")))
        #expect(!original.isSameMessage(as: message(host: "other.example.invalid")))
        #expect(!original.isSameMessage(as: message(account: 2)))
        // Test notifications carry no server identity, so only the same copy is the same message.
        let test = message(isTest: true)
        #expect(test.isSameMessage(as: test))
        #expect(!test.isSameMessage(as: message(isTest: true)))
        #expect(!test.isSameMessage(as: original))

        #expect(original.isSameConversation(as: message("다른 말", seq: 6)))
        #expect(!original.isSameConversation(as: message(channel: "43")))
        #expect(!original.isSameConversation(as: message(account: 2)))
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

    @Test
    func screenConfigurationKeyUsesOnlyCompleteDistinctUUIDs() {
        let rect = DisplayRect(x: 0, y: 0, width: 960, height: 540)
        func display(_ id: UInt32, _ uuid: String?) -> DisplayDescriptor {
            DisplayDescriptor(
                displayId: id, name: "Display \(id)", frame: rect, visibleFrame: rect, isPrimary: id == 1, uuid: uuid
            )
        }
        #expect(ScreenMatcher.configurationKey(for: [display(1, "B"), display(2, "A")]) == "A,B")
        #expect(ScreenMatcher.configurationKey(for: [display(1, "A"), display(3, "B")]) == "A,B")
        #expect(ScreenMatcher.configurationKey(for: []) == nil)
        for invalid in [display(0, "B"), display(2, nil), display(2, ""), display(2, "B,C"), display(2, "A")] {
            #expect(ScreenMatcher.configurationKey(for: [display(1, "A"), invalid]) == nil)
        }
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

        let statusEffects = engine.updateConnectionStatus(.connected)
        #expect(statusEffects.count == 1)
        #expect(engine.snapshot.connectionStatus == .connected)

        let bot = DoorayNotification(
            title: "GitHub Actions",
            subtitle: nil,
            body: "build passed",
            sender: "GitHub Bot",
            cleanBody: "build passed",
            priority: .bot,
            deliveredDate: clock.now(),
            isTest: false,
            channelId: "100",
            channelSeq: 1
        )
        let dm = DoorayNotification(
            title: "이디자인",
            subtitle: nil,
            body: "DM 확인",
            sender: nil,
            cleanBody: "DM 확인",
            priority: .dm,
            deliveredDate: clock.now().addingTimeInterval(1),
            isTest: false,
            channelId: "200",
            channelSeq: 1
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

        let enabledState = LoginItemPolicy.menuState(status: .enabled, location: .eligible, launchAgentConfigured: false)
        #expect(enabledState.isChecked)
        #expect(!enabledState.isMixed)
        #expect(enabledState.title == "로그인 시 자동 시작")

        let approvalState = LoginItemPolicy.menuState(status: .requiresApproval, location: .eligible, launchAgentConfigured: false)
        #expect(!approvalState.isChecked)
        #expect(approvalState.isMixed)
        #expect(approvalState.title.contains("승인 필요"))

        let dmgBlocked = LoginItemPolicy.menuState(status: .notRegistered, location: .mountedVolume, launchAgentConfigured: false)
        #expect(!dmgBlocked.isChecked)
        #expect(dmgBlocked.isEnabled)
        #expect(dmgBlocked.title.contains("/Applications 이동 필요"))

        for status: LoginItemStatus in [.notRegistered, .notFound, .enabled, .requiresApproval] {
            let managed = LoginItemPolicy.menuState(status: status, location: .mountedVolume, launchAgentConfigured: true)
            #expect(managed.isChecked)
            #expect(!managed.isMixed)
            #expect(!managed.isEnabled)
            #expect(managed.title.contains("LaunchAgent에서 관리"))
            #expect(managed.toolTip.contains("등록·실행 상태는 확인하지 않았습니다"))
        }

        let offState = LoginItemPolicy.menuState(status: .notRegistered, location: .eligible, launchAgentConfigured: false)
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

    @Test(arguments: [
        ["DoorayBoard-1.15.0-preview-universal.dmg", "SHA256SUMS.txt"],
        ["DoorayBoard-v1.15.0-universal.dmg", "SHA256SUMS.txt"],
        ["doorayboard-1.15.0-universal.dmg", "SHA256SUMS.txt"],
        ["DoorayBoard-1.14.0-universal.dmg", "SHA256SUMS.txt"],
        ["DoorayBoard-universal.dmg", "SHA256SUMS.txt"],
        ["DoorayBoard.dmg", "SHA256SUMS.txt"],
        ["DoorayBoard.zip", "SHA256SUMS.txt"],
        ["DoorayBoard-1.15.0-arm64.dmg", "SHA256SUMS-arm64.txt"],
        ["DoorayBoard-1.15.0-arm64.dmg", "SHA256SUMS-arm64.txt", "SHA256SUMS.txt"],
        ["DoorayBoard-1.15.0-x86_64.dmg", "SHA256SUMS-x86_64.txt", "SHA256SUMS.txt"],
        ["DoorayBoard-1.15.0-universal.dmg", "SHA256SUMS-arm64.txt"],
        ["DoorayBoard-1.15.0-universal.dmg"],
        ["SHA256SUMS.txt"],
    ])
    func appUpdatePolicyOffersOnlyManualUpdatesWithoutCanonicalPair(filenames: [String]) throws {
        let page = "https://github.com/DdangJin/dooray-board/releases/tag/v1.15.0"
        let download = "https://github.com/DdangJin/dooray-board/releases/download/v1.15.0"
        let json = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v1.15.0",
            "html_url": page,
            "assets": filenames.map { ["name": $0, "browser_download_url": "\(download)/\($0)"] },
        ])
        let release = try #require(AppUpdatePolicy.parseLatestReleaseJSON(json, currentVersion: "1.14.0"))
        #expect(release.releasePageURL.absoluteString == page)
        #expect(release.version == "1.15.0")
        #expect(release.dmgFilename == nil)
        #expect(release.dmgDownloadURL == nil)
        #expect(release.sha256SumsURL == nil)
    }

    @Test(arguments: ["mismatched DMG path", "mismatched checksum path", "untrusted DMG", "untrusted checksum"])
    func appUpdatePolicyDoesNotAdvertiseInvalidCanonicalAssetURLs(problem: String) throws {
        let root = "https://github.com/DdangJin/dooray-board/releases"
        let download = "\(root)/download/v1.15.0"
        let dmg = "DoorayBoard-1.15.0-universal.dmg"
        let sums = "SHA256SUMS.txt"
        let dmgURL = switch problem {
        case "mismatched DMG path": "\(download)/DoorayBoard.dmg"
        case "untrusted DMG": "https://untrusted.example.invalid/\(dmg)"
        default: "\(download)/\(dmg)"
        }
        let sumsURL = switch problem {
        case "mismatched checksum path": "\(download)/SHA256SUMS-arm64.txt"
        case "untrusted checksum": "https://untrusted.example.invalid/\(sums)"
        default: "\(download)/\(sums)"
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v1.15.0",
            "html_url": "\(root)/tag/v1.15.0",
            "assets": [
                ["name": dmg, "browser_download_url": dmgURL],
                ["name": sums, "browser_download_url": sumsURL],
            ],
        ])
        let release = try #require(AppUpdatePolicy.parseLatestReleaseJSON(data, currentVersion: "1.14.0"))
        #expect(release.releasePageURL.absoluteString == "\(root)/tag/v1.15.0")
        #expect(release.dmgFilename == nil)
        #expect(release.dmgDownloadURL == nil)
        #expect(release.sha256SumsURL == nil)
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
