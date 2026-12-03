import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayBoardCore Baseline")
struct CoreBaselineTests {
    @Test("All 27 legacy UserDefaults keys are enumerated")
    func settingsKeyCount() {
        #expect(SettingsKey.allCases.count == 27)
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

    @Test("ScreenMatcher prioritizes displayId+name, then exact name, then partial match")
    func screenMatcherPriority() {
        let rect = DisplayRect(x: 0, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayId: 10, name: "DELL U2723QE", frame: rect, visibleFrame: rect, isPrimary: true),
            DisplayDescriptor(displayId: 20, name: "DELL U2723QE", frame: rect, visibleFrame: rect, isPrimary: false),
            DisplayDescriptor(displayId: 30, name: "TYPE-C", frame: rect, visibleFrame: rect, isPrimary: false),
        ]

        let idMatched = ScreenMatcher.resolveTargetDisplay(named: "DELL U2723QE", preferredDisplayId: 20, in: displays)
        #expect(idMatched?.displayId == 20)

        let partialMatched = ScreenMatcher.resolveTargetDisplay(named: "type-c", preferredDisplayId: nil, in: displays)
        #expect(partialMatched?.displayId == 30)

        #expect(ScreenMatcher.resolveTargetDisplay(named: "Missing", preferredDisplayId: nil, in: displays) == nil)
        #expect(ScreenMatcher.defaultDisplayName(from: displays) == "DELL U2723QE")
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

    @Test("BoardEngineSkeleton coordinates FakeClock, InMemorySettingsStore, and FakeScheduler")
    func boardEngineSkeletonBaseline() {
        let clock = FakeClock()
        let cal = FakeCalendar()
        let store = InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true))
        let scheduler = FakeScheduler(clock: clock)
        let engine = BoardEngineSkeleton(clock: clock, calendar: cal, settingsStore: store, scheduler: scheduler)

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
}
