import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayBoardAdapters Harness")
struct AdaptersHarnessTests {
    private func profileDisplay(_ id: UInt32, _ uuid: String?, name: String = "External") -> DisplayDescriptor {
        let frame = DisplayRect(x: -1280, y: 0, width: 1280, height: 800)
        return DisplayDescriptor(displayId: id, name: name, frame: frame, visibleFrame: frame, isPrimary: id == 1, uuid: uuid)
    }

    @Test
    func displayProfilesRoundTripWithoutCopyingGlobalSettings() throws {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsSettingsStore(defaults: defaults)
        let a = profileDisplay(1, "A", name: "Built-in")
        let b = profileDisplay(2, "B")
        let c = profileDisplay(2, "C")
        let bReconnected = profileDisplay(12, "B")
        let frame = DisplayRect(x: -1000, y: 35, width: 700, height: 610)

        #expect(store.activateDisplayProfile(for: []) == nil)
        let single = try #require(store.activateDisplayProfile(for: [a]))
        #expect(single.displayMode == .banner)
        #expect(single.targetDisplayUUID == "A")
        store.update { $0.toastDuration = 0 }
        let dual = try #require(store.activateDisplayProfile(for: [a, b]))
        #expect(dual.displayMode == .dedicatedBoard)
        #expect(dual.targetDisplayUUID == "B")
        var edited = dual
        edited.displayMode = .banner
        edited.fontScalePercent = 120
        edited.toastDuration = 12
        edited.boardWindowFrame = frame
        edited.boardWindowReferenceVisibleFrame = b.visibleFrame
        store.save(edited)
        for invalid in [[], [a, profileDisplay(2, nil)], [a, profileDisplay(2, "A")], [a, profileDisplay(0, "B")]] {
            #expect(store.activateDisplayProfile(for: invalid) == nil)
            #expect(store.load().targetDisplayUUID == "B")
        }
        store.update {
            $0.boardWindowFrame = nil
            $0.filterMode = .humanOnly
            $0.isBoardHidden = true
            $0.isPaused = true
            $0.playSoundOnHighPriority = true
            $0.privacyModeEnabled = true
            $0.hideFromScreenSharing = true
            $0.cliDisplayOverride = a.name
        }
        #expect(store.activateDisplayProfile(for: [bReconnected, a]) == nil)
        store.update { $0.targetDisplayId = bReconnected.displayId }
        #expect(store.load().boardWindowFrame == frame)
        #expect(store.load().boardWindowReferenceVisibleFrame == b.visibleFrame)

        let replacement = try #require(store.activateDisplayProfile(for: [a, c]))
        #expect(replacement.targetDisplayUUID == "C")
        #expect(replacement.displayMode == .dedicatedBoard)
        #expect(replacement.boardWindowFrame == nil)
        #expect(replacement.fontScalePercent == SettingsSnapshot().fontScalePercent)
        #expect(replacement.cliDisplayOverride == a.name)
        #expect(ScreenMatcher.resolveTargetDisplay(for: replacement, in: [a, c]) == a)
        let returned = try #require(store.activateDisplayProfile(for: [bReconnected, a]))
        #expect(returned.targetDisplayUUID == "B")
        #expect(returned.displayMode == .banner)
        #expect(returned.fontScalePercent == 120)
        #expect(returned.boardWindowFrame == frame)
        #expect(returned.boardWindowReferenceVisibleFrame == b.visibleFrame)
        #expect(returned.toastDuration == 12)
        #expect(store.activateDisplayProfile(for: [a, bReconnected]) == nil)
        #expect(store.activateDisplayProfile(for: [a])?.toastDuration == 0)

        let reopened = UserDefaultsSettingsStore(defaults: defaults)
        let afterRestart = try #require(reopened.activateDisplayProfile(for: [a, bReconnected]))
        #expect(afterRestart.boardWindowFrame == frame)
        #expect(afterRestart.toastDuration == 12)
        #expect(afterRestart.filterMode == .humanOnly)
        #expect(afterRestart.isBoardHidden && afterRestart.isPaused && afterRestart.playSoundOnHighPriority)
        #expect(afterRestart.privacyModeEnabled && afterRestart.hideFromScreenSharing)
        #expect(afterRestart.cliDisplayOverride == nil)
        let record = try #require(defaults.dictionary(forKey: "displayProfilesV1")?["A,B"] as? [String: Any])
        #expect(Set(record.keys) == Set([
            "targetDisplayName", "targetDisplayId", "targetDisplayUUID", "displayStyle", "boardPlacement",
            "boardWindowAlwaysOnTop", "boardWindowFrame", "boardWindowReferenceVisibleFrame", "fontScalePercent",
            "backdropOpacity", "dimStandbyMode", "toastPosition", "toastDuration",
        ]))
        reopened.update {
            $0.boardWindowFrame = nil
            $0.targetDisplayId = nil
            $0.targetDisplayUUID = nil
        }
        _ = reopened.activateDisplayProfile(for: [a])
        let nameOnly = try #require(reopened.activateDisplayProfile(for: [a, b]))
        #expect(nameOnly.targetDisplayName == b.name)
        #expect(nameOnly.targetDisplayId == nil && nameOnly.targetDisplayUUID == nil)
        #expect(nameOnly.boardWindowFrame == nil && nameOnly.boardWindowReferenceVisibleFrame == nil)
    }

    @Test
    func displayProfileMigrationWaitsForPhysicalTargetAndConsumesLegacyOnce() throws {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let a = profileDisplay(1, "A", name: "Built-in")
        let b = profileDisplay(2, "B")
        let c = profileDisplay(2, "C")
        defaults.set(b.name, forKey: "targetDisplayName")
        defaults.set(Int(b.displayId), forKey: "targetDisplayId")
        defaults.set("B", forKey: "targetDisplayUUID")
        defaults.set(DisplayMode.banner.rawValue, forKey: "displayStyle")
        defaults.set(140, forKey: "fontScalePercent")
        defaults.set(0.0, forKey: "toastDuration")
        let store = UserDefaultsSettingsStore(defaults: defaults)
        #expect(store.activateDisplayProfile(for: [a])?.fontScalePercent == FontScale.defaultPercent)
        #expect(store.activateDisplayProfile(for: [a, c])?.displayMode == .dedicatedBoard)
        #expect(defaults.dictionary(forKey: "displayProfilesV1")?["@legacy"] != nil)
        let reopened = UserDefaultsSettingsStore(defaults: defaults)
        let migrated = try #require(reopened.activateDisplayProfile(for: [a, b]))
        #expect(migrated.displayMode == .banner && migrated.targetDisplayUUID == "B")
        #expect(migrated.fontScalePercent == 140 && migrated.toastDuration == 0)
        #expect(defaults.dictionary(forKey: "displayProfilesV1")?["@legacy"] == nil)
        #expect(reopened.activateDisplayProfile(for: [b])?.fontScalePercent == FontScale.defaultPercent)
    }

    @Test
    func displayProfileMigrationKeepsNameOnlySelection() throws {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let a = profileDisplay(1, "A", name: "Built-in")
        let b = profileDisplay(2, "B")
        defaults.set("external", forKey: "targetDisplayName")
        defaults.set(DisplayMode.banner.rawValue, forKey: "displayStyle")

        let store = UserDefaultsSettingsStore(defaults: defaults)
        let migrated = try #require(store.activateDisplayProfile(for: [a, b]))
        #expect(migrated.targetDisplayName == "external")
        #expect(migrated.targetDisplayId == nil && migrated.targetDisplayUUID == nil)
        #expect(migrated.displayMode == .banner)
        #expect(ScreenMatcher.resolveTargetDisplay(for: migrated, in: [a, b]) == b)
    }

    @Test
    func displayProfilesDecodeAppearanceAndDoNotReplaceMissingPhysicalTarget() throws {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let a = profileDisplay(1, "A")
        let b = profileDisplay(2, "B")
        let store = UserDefaultsSettingsStore(defaults: defaults)
        defaults.set(130, forKey: "fontScalePercent")
        defaults.set("unknown", forKey: "displayStyle")
        #expect(store.activateDisplayProfile(for: [a])?.displayMode == .banner)
        #expect(store.load().fontScalePercent == 130)

        defaults.set([
            "A,B": [
                "targetDisplayName": b.name, "targetDisplayId": 2, "targetDisplayUUID": "C",
                "displayStyle": DisplayMode.banner.rawValue, "toastDuration": -1,
                "boardWindowFrame": [0, 0, -1, 500], "boardWindowReferenceVisibleFrame": [0, 0, 1280, 800],
                "backdropOpacity": "unknown",
            ],
            "B": ["displayStyle": "unknown", "targetDisplayName": b.name, "fontScalePercent": 140],
        ], forKey: "displayProfilesV1")
        let profile = try #require(store.activateDisplayProfile(for: [a, b]))
        #expect(ScreenMatcher.resolveTargetDisplay(for: profile, in: [a, b]) == nil)
        #expect(profile.displayMode == .banner && profile.targetDisplayUUID == "C")
        #expect(profile.boardWindowFrame == nil && profile.boardWindowReferenceVisibleFrame == nil)
        #expect(profile.toastDuration == SettingsSnapshot().toastDuration)
        #expect(profile.backdropOpacity == SettingsSnapshot().backdropOpacity)
        #expect(store.activateDisplayProfile(for: [b])?.fontScalePercent == FontScale.defaultPercent)
    }

    @Test("Only account-scoped room rules and percent font sizes are used")
    func accountSettingsOnly() {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let room = "a/" + String(repeating: "a", count: 64) + "/42"
        let keys = ["42", String(repeating: "b", count: 64) + "/42", room]
        let expires = 1_800_010_800.0
        defaults.set("compact", forKey: "fontScale")
        defaults.set(keys, forKey: "mutedChannelIds")
        defaults.set(keys, forKey: "vipChannelIds")
        defaults.set(Dictionary(uniqueKeysWithValues: keys.map { ($0, expires) }), forKey: "mutedUntilByChannelId")
        let loaded = UserDefaultsSettingsStore(defaults: defaults).load()
        #expect(loaded.fontScalePercent == FontScale.defaultPercent)
        #expect(loaded.hiddenChannelIds == [room])
        #expect(loaded.vipChannelIds == [room])
        #expect(loaded.mutedUntilByChannelId == [room: Date(timeIntervalSince1970: expires)])
    }

    @Test("UserDefaultsSettingsStore round-trips settings without touching UserDefaults.standard")
    func settingsKeysRoundTrip() {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        #expect(store.load().enableOnDeviceSummary == true)
        let wakeDate = Date(timeIntervalSince1970: 1_800_000_000)
        let overrideDate = Date(timeIntervalSince1970: 1_800_003_600)
        let focusOverrideDate = Date(timeIntervalSince1970: 1_800_007_200)
        let mutedUntilDate = Date(timeIntervalSince1970: 1_800_010_800)
        let unscopedRoom = String(repeating: "b", count: 64) + "/55502"
        let account = DoorayDeepLinkResolver.accountDiscriminator(host: "alpha.example", memberId: "42")
        let accountRoom = RoomRuleTarget.accountKey("55502", accountDiscriminator: account)

        var input = SettingsSnapshot(
            displayMode: .banner,
            filterMode: .humanOnly,
            includeChannelMention: true,
            mentionKeywords: ["@김개발", "긴급"],
            hiddenChannelIds: [accountRoom],
            mutedUntilByChannelId: [accountRoom: mutedUntilDate],
            doorayMemberId: "998877",
            targetDisplayName: "DELL U2723QE",
            targetDisplayId: 4242,
            targetDisplayUUID: "37D8832A-2D66-02CA-B9F7-8F30A301B230",
            toastDuration: 8.5,
            bannerPosition: .bottomRight,
            isPaused: true,
            pausedUntil: wakeDate,
            quietHoursOption: .weekdays9to18,
            quietHoursOverrideUntil: overrideDate,
            focusSyncOverrideUntil: focusOverrideDate,
            syncWithMacOSFocus: true,
            fontScalePercent: 145,
            backdropOpacity: .solid,
            autoExpireOption: .hour1,
            keepHighPriorityOnAutoExpire: false,
            playSoundOnHighPriority: true,
            isBoardHidden: true,
            dimStandbyMode: true,
            hideFromScreenSharing: true,
            enableGlobalHotKeys: false,
            useDeepLinkOnCardClick: false,
            enableOnDeviceSummary: true,
            vipChannelIds: [accountRoom],
            privacyModeEnabled: true,
            mutedKeywords: ["[staging]"],
            alertSoundName: "Ping",
            customQuietStartMinute: 21 * 60 + 30,
            customQuietEndMinute: 8 * 60,
            customQuietWeekdaysOnly: true,
            boardPlacement: .window,
            boardWindowAlwaysOnTop: true,
            boardWindowFrame: DisplayRect(x: -1280.5, y: 120, width: 960, height: 640)
        )
        input.boardWindowReferenceVisibleFrame = DisplayRect(x: -1280, y: 0, width: 1280, height: 775)
        store.save(input)

        for key in SettingsKey.allCases {
            #expect(defaults.object(forKey: key.rawValue) != nil, "Expected raw key \(key.rawValue) to be written")
        }
        #expect(defaults.stringArray(forKey: SettingsKey.mutedChannelIds.rawValue) == [accountRoom])
        #expect(defaults.dictionary(forKey: SettingsKey.mutedUntilByChannelId.rawValue) as? [String: Double]
                == [accountRoom: mutedUntilDate.timeIntervalSince1970])
        #expect(defaults.stringArray(forKey: SettingsKey.vipChannelIds.rawValue) == [accountRoom])

        let loaded = store.load()
        #expect(loaded == input)

        store.update {
            $0.hiddenChannelIds.insert("alpha.example/55502")
            $0.mutedUntilByChannelId["beta.example/55503"] = mutedUntilDate
            $0.vipChannelIds.insert("Room that has no ID")
            $0.vipChannelIds.insert(unscopedRoom)
            $0.hiddenChannelIds.insert(unscopedRoom)
            $0.mutedUntilByChannelId["55503"] = mutedUntilDate
        }
        let cached = store.load()
        #expect(cached.hiddenChannelIds == input.hiddenChannelIds)
        #expect(cached.mutedUntilByChannelId == input.mutedUntilByChannelId)
        #expect(cached.vipChannelIds == input.vipChannelIds)
        let reloaded = UserDefaultsSettingsStore(defaults: defaults).load()
        #expect(reloaded.hiddenChannelIds == input.hiddenChannelIds)
        #expect(reloaded.mutedUntilByChannelId == input.mutedUntilByChannelId)
        #expect(reloaded.vipChannelIds == input.vipChannelIds)
        #expect(reloaded.boardWindowReferenceVisibleFrame == input.boardWindowReferenceVisibleFrame)

        store.update { $0.enableOnDeviceSummary = false }
        #expect(store.load().enableOnDeviceSummary == false)

        store.update { $0.boardWindowFrame = nil }
        #expect(defaults.object(forKey: SettingsKey.boardWindowFrame.rawValue) == nil)
        #expect(defaults.object(forKey: SettingsKey.boardWindowReferenceVisibleFrame.rawValue) == nil)
        #expect(store.load().boardPlacement == .window)

        defaults.set([10.0, 20.0, 0.0, 300.0], forKey: SettingsKey.boardWindowFrame.rawValue)
        defaults.set("bogus", forKey: SettingsKey.boardPlacement.rawValue)
        let corrupted = store.load()
        #expect(corrupted.boardWindowFrame == nil)
        #expect(corrupted.boardPlacement == .fullScreen)

        defaults.set("invalid", forKey: SettingsKey.displayStyle.rawValue)
        #expect(store.load().displayMode == .dedicatedBoard)
    }

    @Test("APFS atomic rename allocates a fresh inode, so a replaced file differs from the one it replaced")
    func apfsAtomicRenameChangesInode() throws {
        try withTempDirectory { dir in
            let activePath = dir.appendingPathComponent("config.json").path
            let nextPath = dir.appendingPathComponent("config.json.next").path
            try "line-1\n".write(toFile: activePath, atomically: false, encoding: .utf8)

            var st1 = stat()
            #expect(stat(activePath, &st1) == 0)

            try "line-2\n".write(toFile: nextPath, atomically: false, encoding: .utf8)
            #expect(rename(nextPath, activePath) == 0)

            var st2 = stat()
            #expect(stat(activePath, &st2) == 0)
            #expect(st1.st_ino != st2.st_ino)
        }
    }

    @Test("StubURLProtocol supports offline HTTP mocking and redirect blocking")
    func offlineURLProtocolAndRedirectBlocking() async throws {
        let host = "mock-\(UUID().uuidString.lowercased()).example.invalid"
        StubURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://redirected.example.invalid/steal"]
            )!
            return (response, Data("redirect".utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config, delegate: NoRedirectTestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://\(host)/messenger/v1/api/channel/1/logs"))
        let (_, response) = try await session.data(from: url)
        let httpResponse = try #require(response as? HTTPURLResponse)
        #expect(httpResponse.statusCode == 302)
    }

    @Test("Step 4 audit: transient-only update skips UserDefaults write")
    func transientOnlyUpdateSkipsUserDefaultsWrite() {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        store.save(SettingsSnapshot(targetDisplayName: "Primary"))
        // Wipe one key on disk to detect whether update(transientOnly) touches UserDefaults
        defaults.removeObject(forKey: SettingsKey.displayStyle.rawValue)
        _ = store.update {
            $0.cliDisplayOverride = "TempDisplay"
            $0.isMacOSFocusActive = true
        }
        #expect(defaults.object(forKey: SettingsKey.displayStyle.rawValue) == nil)
        #expect(store.load().cliDisplayOverride == "TempDisplay")
        #expect(store.load().isMacOSFocusActive == true)
        let separateStore = UserDefaultsSettingsStore(defaults: defaults)
        #expect(separateStore.load().cliDisplayOverride == nil)
        #expect(separateStore.load().targetDisplayName == "Primary")
    }

    @Test("Step 1: UserDefaultsSettingsStore diff-save preserves untouched keys and invalidates cache on external change")
    func settingsStoreDiffSaveAndCacheInvalidation() throws {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        store.save(SettingsSnapshot(targetDisplayName: "External 27", fontScalePercent: 100))
        #expect(store.load().targetDisplayName == "External 27")

        // Remove an unrelated key from backing store; diff-updating only fontScalePercent must not rewrite targetDisplayName.
        defaults.removeObject(forKey: SettingsKey.targetDisplayName.rawValue)
        _ = store.update { $0.fontScalePercent = 75 }
        #expect(defaults.string(forKey: SettingsKey.targetDisplayName.rawValue) == nil)
        #expect(defaults.integer(forKey: SettingsKey.fontScalePercent.rawValue) == 75)

        // External write triggers UserDefaults.didChangeNotification -> invalidates cache cleanly.
        defaults.set("External 32", forKey: SettingsKey.targetDisplayName.rawValue)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        #expect(store.load().targetDisplayName == "External 32")
    }

    @Test("UserDefaultsSettingsStore normalizes stored percents")
    func settingsStoreFontScalePercent() {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(90, forKey: SettingsKey.fontScalePercent.rawValue)
        #expect(UserDefaultsSettingsStore(defaults: defaults).load().fontScalePercent == 90)

        for (stored, expected) in [(12, 70), (999, 160), (102, 100), (148, 150)] {
            defaults.set(stored, forKey: SettingsKey.fontScalePercent.rawValue)
            #expect(UserDefaultsSettingsStore(defaults: defaults).load().fontScalePercent == expected)
        }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        store.update { $0.fontScalePercent = 157 }
        #expect(defaults.integer(forKey: SettingsKey.fontScalePercent.rawValue) == 155)
    }

    @Test("Step 2: AppleIntelligenceSummarizer prioritizes P1 cards, supports cancelSummary, and enforces timeout", .timeLimit(.minutes(1)))
    func summarizerPriorityQueueCancelAndTimeout() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let startedOrder = LockedArray<String>()
        let (blockerStarted, blockerStartedSink) = AsyncStream<Void>.makeStream()
        let (blockerRelease, blockerReleaseSink) = AsyncStream<Void>.makeStream()
        defer {
            blockerStartedSink.finish()
            blockerReleaseSink.finish()
        }

        let timeout = ManualTimeout()
        let summarizer = AppleIntelligenceSummarizer(
            availabilityOverride: .available,
            inferencer: { request, _ in
                startedOrder.append(request.fingerprint)
                // Hold the first in-flight card deterministically so remaining queued items reorder by priority.
                if request.fingerprint == "blocker-fp" {
                    blockerStartedSink.yield(())
                    var iter = blockerRelease.makeAsyncIterator()
                    _ = await iter.next()
                    return "첫 번째 완료"
                }
                if request.fingerprint == "slow-fp" {
                    timeout.fire()
                    try await waitUntilCancelled()
                }
                return "요약: \(request.fingerprint)"
            },
            waitForTimeout: timeout.wait
        )

        #expect(summarizer.availability == .available)

        func makeCard(title: String, priority: PriorityTier, id: UUID = UUID()) -> ChannelCard {
            let msg = DoorayNotification(
                id: id,
                title: title,
                subtitle: nil,
                body: String(repeating: "가", count: 130),
                cleanBody: String(repeating: "가", count: 130),
                priority: priority,
                deliveredDate: now,
                isTest: false,
                channelId: "c-\(id.uuidString)",
                channelSeq: 1
            )
            return ChannelCard(id: id, channelId: msg.channelId, title: title, messages: [msg])
        }

        let blockerCard = makeCard(title: "Blocker", priority: .bot)
        let botCard = makeCard(title: "BotRoom", priority: .bot)
        let groupCard = makeCard(title: "GroupRoom", priority: .group)
        let p1Card = makeCard(title: "MentionRoom", priority: .mention)
        let cancelledCard = makeCard(title: "CancelledRoom", priority: .dm)

        let results = LockedBox<[String: String?]>([:])
        let (doneStream, doneSink) = AsyncStream<String>.makeStream()
        defer { doneSink.finish() }

        summarizer.summarize(card: blockerCard, fingerprint: "blocker-fp") { _, fp, sum in
            results.withLock { $0[fp] = sum }
            doneSink.yield(fp)
        }
        var blockerIter = blockerStarted.makeAsyncIterator()
        _ = await blockerIter.next()

        summarizer.summarize(card: botCard, fingerprint: "bot-fp") { _, fp, sum in
            results.withLock { $0[fp] = sum }
            doneSink.yield(fp)
        }
        summarizer.summarize(card: groupCard, fingerprint: "group-fp") { _, fp, sum in
            results.withLock { $0[fp] = sum }
            doneSink.yield(fp)
        }
        summarizer.summarize(card: p1Card, fingerprint: "p1-fp") { _, fp, sum in
            results.withLock { $0[fp] = sum }
            doneSink.yield(fp)
        }
        summarizer.summarize(card: cancelledCard, fingerprint: "cancel-fp") { _, fp, sum in
            results.withLock { $0[fp] = sum }
            doneSink.yield(fp)
        }
        summarizer.cancelSummary(forCardId: cancelledCard.id)
        blockerReleaseSink.yield(())

        var doneIter = doneStream.makeAsyncIterator()
        for _ in 0..<5 {
            _ = await doneIter.next()
        }
        #expect(startedOrder.elements == ["blocker-fp", "p1-fp", "group-fp", "bot-fp"])
        #expect(results.withLock { $0["cancel-fp"] ?? "unexpected" } == nil)
        #expect(results.withLock { $0["p1-fp"] ?? nil } == "p1-fp")

        // Timeout check
        let slowCard = makeCard(title: "Slow", priority: .group)
        let slowResult: String? = await withCheckedContinuation { cont in
            summarizer.summarize(card: slowCard, fingerprint: "slow-fp") { _, _, sum in
                cont.resume(returning: sum)
            }
        }
        #expect(slowResult == nil)
    }

    @Test("Milestone 2/8: AppleIntelligenceSummarizer structured outcome returns actionTag, timedOut on timeout, and transientSkip on cancellation", .timeLimit(.minutes(1)))
    func summarizerStructuredOutcomeAndTransientSkip() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let logger = StubLogger()
        let cancelOnStart = LockedBox<(@Sendable () -> Void)?>(nil)
        let timeout = ManualTimeout()
        let summarizer = AppleIntelligenceSummarizer(
            logger: logger,
            debounceSeconds: 0.0,
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                if request.fingerprint == "cancel-fp" { cancelOnStart.value?() }
                if request.fingerprint == "timeout-fp" { timeout.fire() }
                if request.fingerprint == "timeout-fp" || request.fingerprint == "cancel-fp" { try await waitUntilCancelled() }
                return CardSummaryResult(text: "배포 일정 확인 요청", actionTag: "답장 필요")
            },
            waitForTimeout: timeout.wait
        )

        let msg = DoorayNotification(
            title: "릴리즈방",
            subtitle: nil,
            body: String(repeating: "가", count: 130),
            cleanBody: String(repeating: "가", count: 130),
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "c-1",
            channelSeq: 1
        )
        let card = ChannelCard(channelId: "c-1", title: "릴리즈방", messages: [msg])

        func outcome(of fingerprint: String) async -> CardSummaryOutcome {
            await withCheckedContinuation { continuation in
                summarizer.summarizeWithOutcome(card: card, fingerprint: fingerprint) { _, _, outcome in
                    continuation.resume(returning: outcome)
                }
            }
        }
        #expect(await outcome(of: "ok-fp") == .success(CardSummaryResult(text: "배포 일정 확인 요청", actionTag: "답장 필요")))

        #expect(await outcome(of: "timeout-fp") == .timedOut)
        let failure = logger.messages.first { $0.contains("event=summaryFailed") }
        #expect(failure?.contains("reason=timeout") == true)
        // Whether the machine was busy can only be told at the moment of failure.
        for field in ["elapsedMs=", "load1m=", "cores=", "swapUsedMiB=", "memoryPressure="] {
            #expect(failure?.contains(field) == true, "\(field)")
        }

        cancelOnStart.value = { [weak summarizer] in
            summarizer?.cancelSummary(forCardId: card.id)
        }
        #expect(await outcome(of: "cancel-fp") == .transientSkip)

        // Milestone 8: bot prompt uses "봇" fallback sender & multi-message trivial-ack filter drops noise
        let botMsg = DoorayNotification(
            title: "빌드방", subtitle: nil, body: "배포 실패", cleanBody: "배포 실패",
            priority: .bot, deliveredDate: now, isTest: false, channelId: "c-bot", channelSeq: 1
        )
        let botPrompt = AppleIntelligenceSummarizer.buildPrompt(for: ChannelCard(channelId: "c-bot", title: "빌드방", messages: [botMsg]))
        #expect(botPrompt.contains("- 봇: 배포 실패"))

        let trivialAck = DoorayNotification(title: "대화방", subtitle: nil, body: "김개발: 확인했습니다", sender: "김개발", cleanBody: "확인했습니다", priority: .group, deliveredDate: now, isTest: false, channelId: "c-2", channelSeq: 1)
        let meaningful = DoorayNotification(title: "대화방", subtitle: nil, body: "박리드: v1.12.0 QA 진행 요청드립니다", sender: "박리드", cleanBody: "v1.12.0 QA 진행 요청드립니다", priority: .group, deliveredDate: now.addingTimeInterval(1), isTest: false, channelId: "c-2", channelSeq: 2)
        let filteredPrompt = AppleIntelligenceSummarizer.buildPrompt(for: ChannelCard(channelId: "c-2", title: "대화방", messages: [meaningful, trivialAck]))
        #expect(filteredPrompt.contains("v1.12.0 QA 진행 요청드립니다"))
        #expect(!filteredPrompt.contains("- 김개발: 확인했습니다"))
    }

    @Test("GlobalHotKeyManager transient Escape works with global hotkeys disabled and cancels cleanly")
    func transientEscapeRegistrationAndCancellation() {
        let store = InMemorySettingsStore(initial: SettingsSnapshot(enableGlobalHotKeys: false))
        let manager = GlobalHotKeyManager(settingsStore: store, isScreenLocked: { false })
        final class Counter: @unchecked Sendable {
            var escapeCount = 0
            var hotkeyCount = 0
        }
        let counter = Counter()
        manager.onAction = { _ in counter.hotkeyCount += 1 }

        let cancel = manager.registerTransientEscape {
            counter.escapeCount += 1
        }
        manager.dispatchTransientEscapeForTesting()
        #expect(counter.escapeCount == 1)
        #expect(counter.hotkeyCount == 0)

        cancel()
        manager.dispatchTransientEscapeForTesting()
        #expect(counter.escapeCount == 1)

        _ = manager.registerTransientEscape {
            counter.escapeCount += 1
        }
        manager.unregisterTransientEscape()
        manager.dispatchTransientEscapeForTesting()
        #expect(counter.escapeCount == 1)
    }
}
