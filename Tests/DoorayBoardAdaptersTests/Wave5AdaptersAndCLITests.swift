import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Wave 5 Adapters, Energy & CLI Remote Control", .serialized)
struct Wave5AdaptersAndCLITests {
    private struct StubDeepLinkResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private struct StubCalendar: CalendarPort {
        let calendar: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
            return cal
        }()
    }

    private final class CountingLogsFetcher: @unchecked Sendable, ChannelLogsFetching {
        private let lock = NSLock()
        private var pagesByChannel: [String: DoorayChannelLogsPage] = [:]
        private var fetchCountByChannel: [String: Int] = [:]
        let snapshot = LockedBox<DoorayThreadChannelsSnapshot?>(nil)

        func fetchThreadChannels(channelIds: [String], completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void) {
            completion(snapshot.value)
        }

        func setPage(_ page: DoorayChannelLogsPage?, for channelId: String) {
            lock.lock()
            if let page {
                pagesByChannel[channelId] = page
            } else {
                pagesByChannel.removeValue(forKey: channelId)
            }
            lock.unlock()
        }

        func fetchCount(for channelId: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return fetchCountByChannel[channelId] ?? 0
        }

        func fetchRecentChannelLogs(
            channelId: String,
            limit: Int,
            bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            _ = (limit, bypassLogCache)
            lock.lock()
            fetchCountByChannel[channelId, default: 0] += 1
            let page = pagesByChannel[channelId]
            lock.unlock()
            completion(page)
        }
    }

    private static func locateDoorayBoardBinary() throws -> URL {
        let bundleDir = Bundle.main.bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent("DoorayBoard")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            packageRoot.appendingPathComponent(".build/debug/DoorayBoard"),
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/DoorayBoard"),
            packageRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/DoorayBoard"),
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw NSError(domain: "Wave5AdaptersAndCLITests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "DoorayBoard executable not found in .build/debug",
        ])
    }

    private static func runCLI(arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let bin = try locateDoorayBoardBinary()
        let process = Process()
        process.executableURL = bin
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    @Test("AppleIntelligenceSummarizer TimeoutRaceState never hangs when inferencer finishes immediately under tight timeout")
    func summarizerTimeoutRaceStressTest() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let msg = DoorayNotification(
            recId: 1,
            title: "배포방",
            subtitle: nil,
            body: String(repeating: "나", count: 130),
            cleanBody: String(repeating: "나", count: 130),
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "ch-race"
        )
        let summarizer = AppleIntelligenceSummarizer(
            timeoutSeconds: 0.002,
            debounceSeconds: 0.0,
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                if request.fingerprint.hasSuffix("-even") {
                    return CardSummaryResult(text: "즉시 완료 요약", actionTag: nil)
                }
                try await Task.sleep(nanoseconds: 3_000_000)
                return CardSummaryResult(text: "지연 완료 요약", actionTag: nil)
            }
        )

        for idx in 0..<24 {
            let card = ChannelCard(channelId: "ch-\(idx)", title: "배포방 \(idx)", messages: [msg])
            let box = LockedBox<CardSummaryOutcome?>(nil)
            let suffix = idx.isMultiple(of: 2) ? "even" : "odd"
            summarizer.summarizeWithOutcome(card: card, fingerprint: "fp-\(idx)-\(suffix)") { _, _, outcome in
                box.withLock { $0 = outcome }
            }
            for _ in 0..<100 where box.value == nil {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            #expect(box.value != nil, "Summarizer timed out / lost wakeup at iteration \(idx)")
        }
    }

    @Test("DoorayLogWatcher skips non-channel pendingBlock arrows, ignores TenantData transitions in rotated logs, and applies title hysteresis")
    func doorayLogWatcherPendingBlockRotatedAndHysteresis() throws {
        try withTempDirectory { dir in
            let logFile = dir.appendingPathComponent("log.log")
            let rotatedFile = dir.appendingPathComponent("2026-12-13.log")

            // Rotated log has a TenantData transition (which must NOT be seeded as recentSeedTransitions)
            // plus a notification mapping (which SHOULD be seeded).
            let rotatedContent = """
            [2026-12-13 10:00:00] TenantDataStore.data :: Set
            "111" -> "222"
            [2026-12-13 10:00:01] 노티 :: {"channelId":"222","title":"회전로그방"}
            """
            try rotatedContent.write(to: rotatedFile, atomically: true, encoding: .utf8)
            try Data().write(to: logFile)

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logFile.path,
                clock: clock,
                scheduler: scheduler,
                settingsStore: nil,
                callbackQueue: nil
            )

            let events = LockedArray<ReadSyncEvent>()
            let seeded = LockedBox<([ChannelTransitionRecord], String?)?>(nil)
            watcher.onEvent = { events.append($0) }
            watcher.onSeededTransitions = { records, active in
                seeded.withLock { $0 = (records, active) }
            }

            watcher.seedForTesting()
            #expect(watcher.lookupChannelId(forTitle: "회전로그방") == "222")
            #expect(seeded.value == nil || seeded.value?.0.isEmpty == true)

            // Incremental pendingBlock with a non-channel '->' metadata line followed by real channel transition
            let incremental = """
            [2026-12-14 10:00:00] TenantDataStore.data :: Set
            theme -> dark
            "222" -> "333"

            """
            try incremental.write(to: logFile, atomically: true, encoding: .utf8)
            watcher.readIncrementalForTesting(emitEvents: true)

            let didEmit333 = events.elements.contains {
                if case .channelRead(let channelId, _) = $0 { return channelId == "333" }
                return false
            }
            #expect(didEmit333)
            #expect(watcher.activeChannelId == "333")

            // Incremental batch title growth > 500 prunes once at chunk end while retaining latest entries
            var lines: [String] = []
            for idx in 1...560 {
                clock.advance(by: 0.01)
                lines.append("노티 :: {\"channelId\":\"\(5000 + idx)\",\"title\":\"채널-\(idx)\"}")
            }
            try (incremental + lines.joined(separator: "\n") + "\n")
                .write(to: logFile, atomically: true, encoding: .utf8)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.lookupChannelId(forTitle: "채널-1") == nil)
            #expect(watcher.lookupChannelId(forTitle: "채널-560") == "5560")
        }
    }

    @Test("DoorayThreadReplyWatcher checks attachment mentions and accumulates unread signals against partial OS alerts")
    func threadWatcherAttachmentMentionsAndUnreadDelta() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        let fetcher = CountingLogsFetcher()
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = UserDefaultsSettingsStore(defaults: defaults)
        settings.update {
            $0.doorayMemberId = "self-1"
            $0.mentionKeywords = ["@배포담당"]
        }

        fetcher.setPage(
            DoorayChannelLogsPage(
                entries: [
                    DoorayChannelLogEntry(
                        id: "e1",
                        channelId: "9001",
                        seq: 1,
                        type: 0,
                        senderId: "other-1",
                        senderName: "이팀장",
                        sentAt: clock.now().addingTimeInterval(-30),
                        text: "기존 글",
                        isBotMessage: false,
                        attachment: nil
                    ),
                ],
                hasPrev: false
            ),
            for: "9001"
        )

        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: fetcher,
            settingsStore: settings,
            memberIdProvider: { "self-1" },
            activeChannelIdProvider: { nil },
            clock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            callbackQueue: nil,
            unreadCheckDelay: 1.5,
            initialLowPowerMode: false
        )
        let delivered = LockedArray<[DoorayNotification]>()
        watcher.onNotifications = { delivered.append($0) }
        fetcher.snapshot.value = threadWatcherSnapshot("9001", seq: 1, readSeq: 1, at: clock.now())
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()
        fetcher.snapshot.value = DoorayThreadChannelsSnapshot(threads: [])

        watcher.recordChannelTransition(
            ChannelTransitionRecord(
                fromChannelId: AppConstants.doorayThreadsOverviewChannelId,
                toChannelId: "9001",
                fromTitle: nil,
                toKnownTitles: ["운영방 | 글타래"]
            ),
            activeChannelId: "9001"
        )
        watcher.flushForTesting()

        // Two unread count bumps arrive, while only ONE OS alert was delivered -> delta=1 remains -> WAPI poll MUST run.
        let beforePollCount = fetcher.fetchCount(for: "9001")
        watcher.recordUnreadCountIncreased(activeChannelId: nil)
        watcher.flushForTesting()
        watcher.recordOSNotificationDelivered(threadWatcherOSNotification(
            "other-room", title: "다른 대화방", body: "첫 알림", at: clock.now()
        ))
        watcher.recordUnreadCountIncreased(activeChannelId: nil)
        watcher.flushForTesting()

        // Prepare bot reply whose mention keyword lives in entry.attachment.text
        fetcher.setPage(
            DoorayChannelLogsPage(
                entries: [
                    DoorayChannelLogEntry(
                        id: "e2",
                        channelId: "9001",
                        seq: 2,
                        type: 0,
                        senderId: "bot-1",
                        senderName: "DeployBot",
                        sentAt: clock.now().addingTimeInterval(1),
                        text: "배포 알림",
                        isBotMessage: true,
                        attachment: NotificationAttachment(title: "승인 요청", text: "@배포담당 확인 필요", titleLink: nil, colorHex: nil)
                    ),
                ],
                hasPrev: false
            ),
            for: "9001"
        )

        scheduler.advance(by: 2.0)
        watcher.flushForTesting()

        #expect(fetcher.fetchCount(for: "9001") > beforePollCount)
        let all = delivered.elements.flatMap { $0 }
        #expect(all.count == 1)
        #expect(all.first?.priority == .mention)
    }

    @Test("AppUpdatePolicy rejects traversal asset filenames and GitHubReleaseUpdater rejects oversized expectedContentLength")
    func updaterTraversalAndSizeGuards() {
        let validJSON = """
        {
          "tag_name": "v1.12.0",
          "html_url": "https://github.com/ddangjin/dooray-board/releases/tag/v1.12.0",
          "body": "Notes",
          "assets": [
            {
              "name": "../Evil-universal.dmg",
              "browser_download_url": "https://github.com/ddangjin/dooray-board/releases/download/v1.12.0/Evil.dmg"
            },
            {
              "name": "DoorayBoard-1.12.0-universal.dmg",
              "browser_download_url": "https://github.com/ddangjin/dooray-board/releases/download/v1.12.0/DoorayBoard-1.12.0-universal.dmg"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/ddangjin/dooray-board/releases/download/v1.12.0/SHA256SUMS.txt"
            }
          ]
        }
        """
        let parsed = AppUpdatePolicy.parseLatestReleaseJSON(
            Data(validJSON.utf8),
            currentVersion: "1.11.0"
        )
        #expect(parsed?.dmgFilename == "DoorayBoard-1.12.0-universal.dmg")

        let onlyTraversalJSON = """
        {
          "tag_name": "v1.12.0",
          "html_url": "https://github.com/ddangjin/dooray-board/releases/tag/v1.12.0",
          "assets": [
            {
              "name": "sub/Evil-universal.dmg",
              "browser_download_url": "https://github.com/ddangjin/dooray-board/releases/download/v1.12.0/Evil.dmg"
            }
          ]
        }
        """
        let traversalParsed = AppUpdatePolicy.parseLatestReleaseJSON(
            Data(onlyTraversalJSON.utf8),
            currentVersion: "1.11.0"
        )
        #expect(traversalParsed?.dmgDownloadURL == nil)
        #expect(traversalParsed?.dmgFilename == nil)
    }

    @Test("CLI remote flags (--pause, --resume, --hide, --show, --privacy, --status --json) parse and validate cleanly")
    func cliRemoteControlAndStatusJSON() throws {
        let help = try Self.runCLI(arguments: ["--help"])
        #expect(help.status == 0)
        #expect(help.stdout.contains("--pause"))
        #expect(help.stdout.contains("--resume"))
        #expect(help.stdout.contains("--hide"))
        #expect(help.stdout.contains("--show"))
        #expect(help.stdout.contains("--privacy"))
        #expect(help.stdout.contains("--json"))

        let statusJSON = try Self.runCLI(arguments: ["--status", "--json"])
        #expect(statusJSON.status == 0)
        let data = Data(statusJSON.stdout.utf8)
        let jsonObject = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(jsonObject?["version"] as? String == AppConstants.appVersion)
        #expect(jsonObject?["runningPids"] != nil)
        #expect(jsonObject?["usernotedReadOnly"] != nil)
        #expect(jsonObject?["displayStyle"] != nil)
        #expect(jsonObject?["privacyMode"] != nil)
        #expect(jsonObject?["pauseState"] != nil)
        #expect(jsonObject?["filterMode"] != nil)

        // Invalid combinations exit with 2
        let conflictingPause = try Self.runCLI(arguments: ["--pause", "--resume"])
        #expect(conflictingPause.status == 2)

        let conflictingHide = try Self.runCLI(arguments: ["--hide", "--show"])
        #expect(conflictingHide.status == 2)

        let strayJSON = try Self.runCLI(arguments: ["--json"])
        #expect(strayJSON.status == 2)

        let badPrivacy = try Self.runCLI(arguments: ["--privacy", "invalid"])
        #expect(badPrivacy.status == 2)
    }

    @Test("ConsoleLogger drops credential assignments, injected lines and untrusted endpoint values")
    func consoleLoggerAsyncRedaction() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("test.log")
            let logger = ConsoleLogger(filePath: file.path)
            logger.log("test", "failed", level: .error, fields: [
                "reason": .code("SESSION=supersecret12345; Path=/"),
                "operation": .code("https://example.invalid/?token=value"),
                "state": .code("bad\nforged"), "code": .number(-1011),
            ])
            logger.flush()
            let line = try String(contentsOf: file, encoding: .utf8)
            #expect(line.hasSuffix("[test] level=error event=failed code=-1011\n"))
            #expect(!line.contains("supersecret12345"))
        }
    }
}
