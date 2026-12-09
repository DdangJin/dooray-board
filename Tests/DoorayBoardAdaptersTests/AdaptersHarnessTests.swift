import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayBoardAdapters Harness")
struct AdaptersHarnessTests {
    @Test("UserDefaultsSettingsStore preserves all 28 keys without touching UserDefaults.standard")
    func legacy28KeysRoundTrip() {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        #expect(store.load().enableOnDeviceSummary == true)
        let wakeDate = Date(timeIntervalSince1970: 1_800_000_000)
        let overrideDate = Date(timeIntervalSince1970: 1_800_003_600)
        let focusOverrideDate = Date(timeIntervalSince1970: 1_800_007_200)

        let input = SettingsSnapshot(
            displayMode: .banner,
            filterMode: .dmAndMentionOnly,
            includeChannelMention: true,
            mentionKeywords: ["@김개발", "긴급"],
            hiddenChannelTitles: ["잡담방", "알림방"],
            cachedTitleToChannelId: ["프로덕션 배포방": "55501"],
            doorayMemberId: "998877",
            targetDisplayName: "DELL U2723QE",
            targetDisplayId: 4242,
            toastDuration: 8.5,
            bannerPosition: .bottomRight,
            isPaused: true,
            pausedUntil: wakeDate,
            quietHoursOption: .weekdays9to18,
            quietHoursOverrideUntil: overrideDate,
            focusSyncOverrideUntil: focusOverrideDate,
            syncWithMacOSFocus: true,
            fontScale: .large,
            backdropOpacity: .solid,
            autoExpireOption: .hour1,
            keepHighPriorityOnAutoExpire: false,
            playSoundOnHighPriority: true,
            isBoardHidden: true,
            dimStandbyMode: true,
            hideFromScreenSharing: true,
            enableGlobalHotKeys: false,
            useDeepLinkOnCardClick: false,
            enableOnDeviceSummary: true
        )
        store.save(input)

        // Verify raw physical keys match legacy contract (ADR-0005)
        for key in SettingsKey.allCases {
            #expect(defaults.object(forKey: key.rawValue) != nil, "Expected raw key \(key.rawValue) to be written")
        }
        #expect(defaults.stringArray(forKey: "mutedTitles") == ["알림방", "잡담방"])

        let loaded = store.load()
        #expect(loaded == input)

        store.update { $0.enableOnDeviceSummary = false }
        #expect(store.load().enableOnDeviceSummary == false)

        // Legacy "fullScreen" raw value compatibility
        defaults.set("fullScreen", forKey: SettingsKey.displayStyle.rawValue)
        #expect(store.load().displayMode == .dedicatedBoard)
    }

    @Test("ReadOnlySQLiteProbe opens read-only and clones via :memory: backup with zero temp files")
    func readOnlyAndInMemoryCookieBackup() throws {
        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("Cookies")
            withTempSQLiteDB(at: dbURL.path) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'isolated-secret', 200, 100);")
            }

            let probe = ReadOnlySQLiteProbe.canOpenReadOnly(at: dbURL.path)
            #expect(probe == .ok)

            let token = ReadOnlySQLiteProbe.queryValueInMemoryBackup(
                dbPath: dbURL.path,
                sql: "SELECT value FROM cookies WHERE host_key = ? AND name = ? LIMIT 1",
                bindings: [".dooray.com", "SESSION"]
            )
            #expect(token == "isolated-secret")

            let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(contents == ["Cookies"])
        }
    }

    @Test("APFS atomic rename allocates a fresh inode for log rotation detection")
    func apfsAtomicRenameChangesInode() throws {
        try withTempDirectory { dir in
            let activePath = dir.appendingPathComponent("log.log").path
            let nextPath = dir.appendingPathComponent("log.log.next").path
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

    @Test("Step 4 audit: ReadOnlySQLiteProbe reports ENOENT as .error and transient-only update skips UserDefaults write")
    func probeENOENTAndTransientOnlyUpdate() throws {
        try withTempDirectory { dir in
            let missing = dir.appendingPathComponent("does-not-exist").path
            let missingProbe = ReadOnlySQLiteProbe.canOpenReadOnly(at: missing)
            if case .error = missingProbe {
                // expected
            } else {
                Issue.record("Expected .error for missing path, got \(missingProbe)")
            }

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
        }
    }

    @Test("Step 1: UserDefaultsSettingsStore diff-save preserves untouched keys and invalidates cache on external change")
    func settingsStoreDiffSaveAndCacheInvalidation() throws {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        store.save(SettingsSnapshot(targetDisplayName: "External 27", fontScale: .normal))
        #expect(store.load().targetDisplayName == "External 27")

        // Remove an unrelated key from backing store; diff-updating only fontScale must not rewrite targetDisplayName.
        defaults.removeObject(forKey: SettingsKey.targetDisplayName.rawValue)
        _ = store.update { $0.fontScale = .large }
        #expect(defaults.string(forKey: SettingsKey.targetDisplayName.rawValue) == nil)
        #expect(defaults.string(forKey: SettingsKey.fontScale.rawValue) == FontScaleOption.large.rawValue)

        // External write triggers UserDefaults.didChangeNotification -> invalidates cache cleanly.
        defaults.set("External 32", forKey: SettingsKey.targetDisplayName.rawValue)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        #expect(store.load().targetDisplayName == "External 32")
    }
}
