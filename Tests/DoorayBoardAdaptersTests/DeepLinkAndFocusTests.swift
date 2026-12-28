import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import ServiceManagement
import Testing

@Suite("DeepLink, FocusMode, LogRotator, HotKey & Workspace Adapters")
struct DeepLinkAndFocusTests {
    @Test("DoorayDeepLinkResolver.sanitizeDomain and isStrictAsciiDigits enforce strict validation")
    func sanitizeDomainAndAsciiDigits() {
        #expect(DoorayDeepLinkResolver.sanitizeDomain("https://example.dooray.com/") == "example.dooray.com")
        #expect(DoorayDeepLinkResolver.sanitizeDomain("http://sub.example.dooray.com///") == "sub.example.dooray.com")
        #expect(DoorayDeepLinkResolver.sanitizeDomain("bad host!name") == nil)
        #expect(DoorayDeepLinkResolver.sanitizeDomain("bad..dooray.com") == nil)
        #expect(DoorayDeepLinkResolver.sanitizeDomain("-bad.dooray.com") == nil)
        #expect(DoorayDeepLinkResolver.sanitizeDomain("nodot") == nil)

        #expect(DoorayDeepLinkResolver.isStrictAsciiDigits("4218237920827996422"))
        #expect(!DoorayDeepLinkResolver.isStrictAsciiDigits("1234?foo=bar"))
        #expect(!DoorayDeepLinkResolver.isStrictAsciiDigits("١٢٣"))
        #expect(!DoorayDeepLinkResolver.isStrictAsciiDigits(nil))
        #expect(!DoorayDeepLinkResolver.isStrictAsciiDigits(""))
    }

    @Test("DoorayDeepLinkResolver.parseDomain prefers currentTenantId + accessDomainName, falls back to default then first")
    func parseDomainPrecedence() throws {
        // PARITY_MATRIX §1.3 L217-229 (4 assertions)
        let migrationConfig = try #require("""
        {"currentTenantId":"t-2","tenantDomains":[
          {"id":"t-1","default":true,"domain":"alpha.dooray.com"},
          {"id":"t-2","default":false,"domain":"alpha.dooray.com","accessDomainName":"beta.dooray.com"}
        ]}
        """.data(using: .utf8))
        #expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: migrationConfig) == "beta.dooray.com")

        let defaultConfig = try #require("""
        {"tenantDomains":[
          {"id":"t-1","default":false,"domain":"first.dooray.com"},
          {"id":"t-2","default":true,"domain":"default.dooray.com"}
        ]}
        """.data(using: .utf8))
        #expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: defaultConfig) == "default.dooray.com")

        let firstConfig = try #require("""
        {"tenantDomains":[{"id":"t-1","domain":"only.dooray.com"}]}
        """.data(using: .utf8))
        #expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: firstConfig) == "only.dooray.com")

        #expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: Data("{bad".utf8)) == nil)
    }

    @Test("DoorayDeepLinkResolver invalidates cached config via StatSnapshot on atomic replace and builds valid URLs")
    func liveStatInvalidationAndURLBuilder() throws {
        try withTempDirectory { dir in
            let configURL = dir.appendingPathComponent("config.json")
            let initialJSON = """
            {"currentTenantId":"t1","tenantDomains":[{"id":"t1","domain":"alpha.dooray.com"}]}
            """
            try initialJSON.write(to: configURL, atomically: true, encoding: .utf8)

            let resolver = DoorayDeepLinkResolver(configPath: configURL.path)
            #expect(resolver.apiHost == "alpha.dooray.com")
            #expect(
                resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.absoluteString
                    == "dooray-messenger-pubo://alpha.dooray.com/messenger/channel/55501?memberId=998877"
            )
            #expect(resolver.buildChannelURL(channelId: "55501?x=1", memberId: "998877") == nil)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: nil) == nil)

            let nextURL = dir.appendingPathComponent("config.json.next")
            let updatedJSON = """
            {"currentTenantId":"t2","tenantDomains":[{"id":"t2","accessDomainName":"beta.dooray.com","domain":"alpha.dooray.com"}]}
            """
            try updatedJSON.write(to: nextURL, atomically: false, encoding: .utf8)
            #expect(rename(nextURL.path, configURL.path) == 0)

            #expect(resolver.apiHost == "beta.dooray.com")
            #expect(
                resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.absoluteString
                    == "dooray-messenger-pubo://beta.dooray.com/messenger/channel/55501?memberId=998877"
            )
        }
    }

    @Test("A valid config with no tenants clears the cached domain, but transient failures do not")
    func emptyTenantConfigInvalidatesCachedLink() throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            try #"{"tenantDomains":[{"domain":"alpha.dooray.com"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.host == "alpha.dooray.com")

            try FileManager.default.removeItem(at: config)
            #expect(resolver.apiHost == "alpha.dooray.com")
            try "{bad".write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == "alpha.dooray.com")
            try #"{"tenantDomains":[{"domain":"invalid"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == "alpha.dooray.com")

            try #"{"tenantDomains":[]}"#.write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877") == nil)

            try "{bad".write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == nil)

            try #"{"tenantDomains":[{"domain":"beta.dooray.com"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == "beta.dooray.com")
        }
    }

    @Test("An explicit tenant switch disables the previous host until the selected tenant has a valid domain", arguments: [
        #"{"id":"t2"},"#,
        #"{"id":"t2","domain":"invalid"},"#,
        ""
    ])
    func unresolvedTenantSwitchInvalidatesCachedHost(selectedTenant: String) throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            let previousTenant = #"{"id":"t1","default":true,"domain":"alpha.dooray.com"}"#
            func replaceConfig(_ json: String) throws {
                try json.write(to: config, atomically: true, encoding: .utf8)
            }

            try replaceConfig(#"{"currentTenantId":"t1","tenantDomains":[\#(previousTenant)]}"#)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            #expect(resolver.apiHost == "alpha.dooray.com")

            try replaceConfig(#"{"currentTenantId":" t1 ","tenantDomains":[{"id":"t1","domain":"invalid"}]}"#)
            #expect(resolver.apiHost == "alpha.dooray.com")
            try replaceConfig(#"{"currentTenantId":" ","tenantDomains":[{"id":"t1","domain":"invalid"}]}"#)
            #expect(resolver.apiHost == "alpha.dooray.com")
            try replaceConfig("{bad")
            #expect(resolver.apiHost == "alpha.dooray.com")

            let switched = #"{"currentTenantId":"t2","tenantDomains":[\#(selectedTenant)\#(previousTenant)]}"#
            try replaceConfig(switched)
            #expect(resolver.apiHost == nil)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877") == nil)

            try replaceConfig("{bad")
            #expect(resolver.apiHost == nil)
            try replaceConfig(switched)
            #expect(resolver.apiHost == nil)

            try replaceConfig(#"{"currentTenantId":"t2","tenantDomains":[\#(previousTenant),{"id":"t2","domain":"beta.dooray.com"}]}"#)
            #expect(resolver.apiHost == "beta.dooray.com")
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.host == "beta.dooray.com")
        }
    }

    @Test("A partial tenant switch opens Messenger without routing to the previous tenant", arguments: [
        nil, "null", "{}", #"[{"id":"t1","domain":"alpha.dooray.com"},null]"#
    ] as [String?])
    func partialTenantSwitchDoesNotActivatePreviousRoom(domains: String?) throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            func replaceConfig(_ json: String) throws {
                try json.write(to: config, atomically: true, encoding: .utf8)
            }
            try replaceConfig(#"{"currentTenantId":"t1","tenantDomains":[{"id":"t1","domain":"alpha.dooray.com"}]}"#)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let host = "alpha.dooray.com"
            let generation: UInt64 = 7
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .priorityAll,
                doorayMemberId: "998877", useDeepLinkOnCardClick: true
            ))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                settingsStore: settings, callbackQueue: nil, apiHostProvider: { resolver.apiHost },
                accountScopeProvider: { _ in .init(generation: generation) }
            )
            watcher.seedForTesting()
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver, readSyncWatcher: watcher,
                activationAccountGeneration: { $0 == host ? generation : nil }
            )
            var item = DoorayNotification(
                recId: 1, title: "Room", subtitle: nil, body: "Message",
                deliveredDate: clock.now(), isTest: false, channelId: "55501"
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            _ = engine.show(item)

            let url = try #require(URL(string: "dooray-messenger-pubo://alpha.dooray.com/messenger/channel/55501?memberId=998877"))
            let openRoom: [BoardEffect] = [.executeActivation(.openDeepLink(url))]
            let openMessenger: [BoardEffect] = [.executeActivation(.activateMessenger)]
            let domainField = domains.map { #","tenantDomains":\#($0)"# } ?? ""
            try #require(engine.activateNotification(notificationId: item.id) == openRoom)

            try replaceConfig(#"{"currentTenantId":" t1 "\#(domainField)}"#)
            #expect(engine.activateNotification(notificationId: item.id) == openRoom)
            try replaceConfig("{bad")
            #expect(engine.activateNotification(notificationId: item.id) == openRoom)

            try replaceConfig(#"{"currentTenantId":"t2"\#(domainField)}"#)
            #expect(engine.activateNotification(notificationId: item.id) == openMessenger)
            #expect(resolver.apiHost == nil)
            try replaceConfig("{bad")
            #expect(engine.activateNotification(notificationId: item.id) == openMessenger)
            #expect(resolver.apiHost == nil)

            try replaceConfig(#"{"currentTenantId":"t2","tenantDomains":[{"id":"t2","domain":"beta.dooray.com"}]}"#)
            #expect(resolver.apiHost == "beta.dooray.com")
            #expect(engine.activateNotification(notificationId: item.id) == openMessenger)
        }
    }

    @Test("Host retention follows the selected tenant, not the way it was selected",
          arguments: ["explicit", "default", "first"], ["explicit", "default", "first"])
    func effectiveTenantSelectionPreservesOnlyItsOwnHost(from: String, to: String) throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            func select(_ id: String, using mode: String, domain: String) throws {
                let selected = #"{"id":"\#(id)","default":\#(mode == "default"),"domain":"\#(domain)"}"#
                let other = id == "t2"
                    ? #"{"id":"t1","default":false,"domain":"alpha.dooray.com"}"#
                    : #"{"id":"t2","default":false,"domain":"beta.dooray.com"}"#
                let entries = mode == "first" ? [selected, other] : [other, selected]
                let selector = mode == "explicit" ? #""currentTenantId":"\#(id)","# : ""
                try #"{\#(selector)"tenantDomains":[\#(entries.joined(separator: ","))]}"#
                    .write(to: config, atomically: true, encoding: .utf8)
            }

            try select("t1", using: from, domain: "alpha.dooray.com")
            #expect(resolver.apiHost == "alpha.dooray.com")
            try select("t1", using: to, domain: "")
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.host == "alpha.dooray.com")

            try select("t2", using: to, domain: "")
            #expect(resolver.apiHost == nil)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877") == nil)
            try "{bad".write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == nil)

            try select("t2", using: to, domain: "beta.dooray.com")
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.host == "beta.dooray.com")
        }
    }

    @Test("An anonymous selection among several tenants cannot reuse another host")
    func ambiguousAnonymousSelectionInvalidatesCachedHost() throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            let resolver = DoorayDeepLinkResolver(configPath: config.path)

            try #"{"tenantDomains":[{"default":true,"domain":"alpha.dooray.com"},{"id":"t2","domain":"beta.dooray.com"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == "alpha.dooray.com")

            try #"{"tenantDomains":[{"domain":"alpha.dooray.com"},{"default":true,"domain":""}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877") == nil)
        }
    }

    @Test("Removing the selected tenant clears the routing host even without a selector change")
    func removedSelectedTenantInvalidatesCachedHost() throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            func replaceConfig(_ json: String) throws {
                try json.write(to: config, atomically: true, encoding: .utf8)
            }

            try replaceConfig(#"{"currentTenantId":"t1","tenantDomains":[{"id":"t1","domain":"alpha.dooray.com"}]}"#)
            #expect(resolver.apiHost == "alpha.dooray.com")

            try replaceConfig("{bad")
            #expect(resolver.apiHost == "alpha.dooray.com")
            try replaceConfig(#"{"currentTenantId":"t1","tenantDomains":[{"id":"t1","domain":"invalid"}]}"#)
            #expect(resolver.apiHost == "alpha.dooray.com")

            let removed = #"{"currentTenantId":"t1","tenantDomains":[{"id":"t2","default":true,"domain":"beta.dooray.com"}]}"#
            try replaceConfig(removed)
            #expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: Data(removed.utf8)) == nil)
            #expect(resolver.apiHost == nil)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877") == nil)

            try replaceConfig("{bad")
            #expect(resolver.apiHost == nil)

            try replaceConfig(#"{"currentTenantId":"t1","tenantDomains":[{"id":"t1","domain":"restored.dooray.com"}]}"#)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.host == "restored.dooray.com")
        }
    }

    @Test("A selected tenant missing from the config cannot borrow the default tenant's host", arguments: [false, true])
    func missingSelectedTenantDoesNotUseDefault(warmDefault: Bool) throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            let defaultTenant = #"{"id":"t1","default":true,"domain":"alpha.dooray.com"}"#
            let resolver = DoorayDeepLinkResolver(configPath: config.path)

            if warmDefault {
                try #"{"tenantDomains":[\#(defaultTenant)]}"#
                    .write(to: config, atomically: true, encoding: .utf8)
                #expect(resolver.apiHost == "alpha.dooray.com")
            }

            let missing = #"{"currentTenantId":"t2","tenantDomains":[\#(defaultTenant)]}"#
            try missing.write(to: config, atomically: true, encoding: .utf8)
            #expect(DoorayDeepLinkResolver.parseDomain(fromConfigData: Data(missing.utf8)) == nil)
            #expect(resolver.apiHost == nil)
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877") == nil)

            try "{bad".write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == nil)

            try #"{"currentTenantId":"t2","tenantDomains":[\#(defaultTenant),{"id":"t2","accessDomainName":"invalid"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == nil)

            try #"{"currentTenantId":"t2","tenantDomains":[\#(defaultTenant),{"id":"t2","accessDomainName":"invalid","domain":"beta.dooray.com"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == "beta.dooray.com")
            #expect(resolver.buildChannelURL(channelId: "55501", memberId: "998877")?.host == "beta.dooray.com")

            try #"{"currentTenantId":" ","tenantDomains":[\#(defaultTenant)]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == "alpha.dooray.com")

            try missing.write(to: config, atomically: true, encoding: .utf8)
            #expect(resolver.apiHost == nil)
        }
    }

    @Test("FocusModeWatcher.parseAssertionsData parses active, expired, indefinite, and malformed JSON")
    func focusAssertionsParser() throws {
        // PARITY_MATRIX §1.5 L256-273 (3 assertions + extra edge cases)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowRef = now.timeIntervalSinceReferenceDate

        let futureJSON = try #require("""
        {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(nowRef + 600)}}]}]}
        """.data(using: .utf8))
        if case .active(let endDate) = FocusModeWatcher.parseAssertionsData(futureJSON, now: now) {
            #expect(endDate != nil)
        } else {
            Issue.record("Expected Focus active for future end date")
        }

        let expiredJSON = try #require("""
        {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(nowRef - 60)}}]}]}
        """.data(using: .utf8))
        #expect(FocusModeWatcher.parseAssertionsData(expiredJSON, now: now) == .inactive)

        #expect(FocusModeWatcher.parseAssertionsData(Data("{bad json".utf8), now: now) == .transientParseError)

        let indefiniteJSON = try #require("""
        {"data":[{"storeAssertionRecords":[{"assertionDetails":{}}]}]}
        """.data(using: .utf8))
        #expect(FocusModeWatcher.parseAssertionsData(indefiniteJSON, now: now) == .active(endDate: nil))
    }

    @Test("FocusModeWatcher .noAccess resets isFocusActive to false without spin loops")
    func focusWatcherNoAccessResetsWithoutSpinLoop() throws {
        try withTempDirectory { dir in
            let assertionsURL = dir.appendingPathComponent("Assertions.json")
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let logger = StubLogger()

            let futureRef = clock.now().timeIntervalSinceReferenceDate + 600
            let json = """
            {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(futureRef)}}]}]}
            """
            try json.write(to: assertionsURL, atomically: true, encoding: .utf8)

            let states = LockedArray<Bool>()
            let watcher = FocusModeWatcher(
                dndDirPath: dir.path,
                assertionsPath: assertionsURL.path,
                clock: clock,
                scheduler: scheduler,
                logger: logger,
                callbackQueue: nil
            )
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()

            #expect(watcher.isFocusActive == true)
            #expect(states.elements == [true])
            // One expiry timer scheduled for endDate + 0.5s
            #expect(scheduler.pendingCount == 1)

            // Revoke read permission -> .noAccess resets focus to false and cancels timers (no retry spin)
            #expect(chmod(assertionsURL.path, 0o000) == 0)
            defer { _ = chmod(assertionsURL.path, 0o600) }

            watcher.checkNowForTesting()
            #expect(watcher.isFocusActive == false)
            #expect(states.elements == [true, false])
            #expect(scheduler.pendingCount == 0)

            // Repeated checkNow under .noAccess stays false without scheduling retry timers
            watcher.checkNowForTesting()
            #expect(watcher.isFocusActive == false)
            #expect(states.elements == [true, false])
            #expect(scheduler.pendingCount == 0)
            watcher.stop()
        }
    }

    enum FocusPermissionCheck: CaseIterable {
        case checkIfChanged
        case vnodeEvent
    }

    @Test("Permission-only revocation clears indefinite Focus without forcing a read", arguments: FocusPermissionCheck.allCases)
    func focusWatcherPermissionOnlyRevocation(_ check: FocusPermissionCheck) throws {
        try withTempDirectory { dir in
            let watched = dir.appendingPathComponent("DB")
            try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: false)
            let assertions = dir.appendingPathComponent("Assertions.json")
            let originalFile = watched.appendingPathComponent("Original.json")
            let replacement = dir.appendingPathComponent("Replacement.json")
            let active = Data(#"{"data":[{"storeAssertionRecords":[{}]}]}"#.utf8)
            try Data(#"{"data":[]}"#.utf8).write(to: originalFile)
            try active.write(to: replacement)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: originalFile)
            let target = check == .vnodeEvent ? originalFile : replacement
            defer { _ = chmod(target.path, 0o600) }

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = FocusModeWatcher(
                dndDirPath: watched.path, assertionsPath: assertions.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let states = LockedArray<Bool>()
            let activated = DispatchSemaphore(value: 0)
            let deactivated = DispatchSemaphore(value: 0)
            watcher.onFocusStateChanged = { state in
                states.append(state)
                if state {
                    activated.signal()
                } else if states.elements == [false, true, false] {
                    deactivated.signal()
                }
            }
            watcher.start()
            defer { watcher.stop() }
            try #require(watcher.isUsingKqueueModeForTesting)

            try #require(states.elements == [false])
            switch check {
            case .checkIfChanged:
                // Point outside both watched vnodes and prime the cache before chmod.
                try FileManager.default.removeItem(at: assertions)
                try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: target)
                watcher.checkNowForTesting()
            case .vnodeEvent:
                let original = StatSnapshot.capture(path: assertions.path)
                try active.write(to: target)
                try #require(activated.wait(timeout: .now() + 30) == .success)
                try #require(StatSnapshot.capture(path: assertions.path).inode == original.inode)
            }

            try #require(watcher.isFocusActive)
            let readable = StatSnapshot.capture(path: assertions.path)
            try #require(chmod(target.path, 0o000) == 0)
            try #require(StatSnapshot.capture(path: assertions.path) == readable)
            try #require(FocusModeWatcher.readFocusState(at: assertions.path, now: clock.now()) == .noAccess)

            switch check {
            case .checkIfChanged:
                watcher.checkIfChanged()
            case .vnodeEvent:
                #expect(deactivated.wait(timeout: .now() + 30) == .success)
            }
            watcher.syncForTesting()
            #expect(!watcher.isFocusActive)
            #expect(states.elements == [false, true, false])
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("FocusModeWatcher retries transientParseError once without spin loop and fires expiry timer")
    func focusTransientRetryAndExpiry() throws {
        try withTempDirectory { dir in
            let assertionsURL = dir.appendingPathComponent("Assertions.json")
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)

            try Data("{malformed".utf8).write(to: assertionsURL)

            let states = LockedArray<Bool>()
            let watcher = FocusModeWatcher(
                dndDirPath: dir.path,
                assertionsPath: assertionsURL.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()

            // One 0.25s retry scheduled
            #expect(scheduler.pendingCount == 1)
            scheduler.advance(by: 0.25)
            watcher.syncForTesting()
            // Still malformed -> allowRetry=false on retry prevents spin loop
            #expect(scheduler.pendingCount == 0)

            // Write active focus ending in 10s, verify expiry timer turns it off at +10.5s
            let endRef = clock.now().addingTimeInterval(10.0).timeIntervalSinceReferenceDate
            let activeJSON = """
            {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(endRef)}}]}]}
            """
            try activeJSON.write(to: assertionsURL, atomically: true, encoding: .utf8)
            watcher.checkNowForTesting()
            #expect(watcher.isFocusActive == true)
            #expect(states.elements == [true])

            scheduler.advance(by: 10.6)
            watcher.syncForTesting()
            #expect(watcher.isFocusActive == false)
            #expect(states.elements == [true, false])
            watcher.stop()
        }
    }

    @Test("Sync toggle retains the expiration deadline", arguments: [[10.0], [6, 10], [6, nil]] as [[Double?]])
    func focusExpiryAfterSyncToggle(expirations: [Double?]) throws {
        try withTempDirectory { dir in
            let fixtures = dir.appendingPathComponent("DB")
            try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: false)
            let valid = fixtures.appendingPathComponent("Valid.json")
            let malformed = fixtures.appendingPathComponent("Malformed.json")
            let assertions = dir.appendingPathComponent("Assertions.json")
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let records = expirations.map { duration in
                guard let duration else { return "{}" }
                let end = clock.now().timeIntervalSinceReferenceDate + duration
                return #"{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\#(end)}}"#
            }.joined(separator: ",")
            try Data(#"{"data":[{"storeAssertionRecords":[\#(records)]}]}"#.utf8).write(to: valid)
            try Data("{malformed".utf8).write(to: malformed)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: valid)

            let states = LockedArray<Bool>()
            let watcher = FocusModeWatcher(
                dndDirPath: fixtures.path, assertionsPath: assertions.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()
            defer { watcher.stop() }
            try #require(states.elements == [true])

            try FileManager.default.removeItem(at: assertions)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: malformed)
            watcher.setSyncEnabled(false)
            watcher.setSyncEnabled(true)
            watcher.syncForTesting()
            scheduler.advance(by: 7, drain: watcher.syncForTesting)
            #expect(states.elements == [true])
            #expect(watcher.isFocusActive)

            scheduler.advance(by: 4, drain: watcher.syncForTesting)
            let remainsActive = expirations.contains(nil)
            #expect(watcher.isFocusActive == remainsActive)
            #expect(states.elements == (remainsActive ? [true] : [true, false]))
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("Malformed Focus reads retain known activity only until it expires",
          arguments: [[10.0], [6, 10], [6, nil]] as [[Double?]], [false, true])
    func focusExpiryWithMalformedAssertions(expirations: [Double?], moveWallClockBack: Bool) throws {
        try withTempDirectory { dir in
            let fixtures = dir.appendingPathComponent("DB")
            try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: false)
            let valid = fixtures.appendingPathComponent("Valid.json")
            let malformed = fixtures.appendingPathComponent("Malformed.json")
            let assertions = dir.appendingPathComponent("Assertions.json")
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: start)
            let scheduler = FakeScheduler(clock: moveWallClockBack ? FakeClock(initialDate: start) : clock)
            let records = expirations.map { duration in
                guard let duration else { return "{}" }
                let end = clock.now().timeIntervalSinceReferenceDate + duration
                return #"{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\#(end)}}"#
            }.joined(separator: ",")
            try Data(#"{"data":[{"storeAssertionRecords":[\#(records)]}]}"#.utf8).write(to: valid)
            try Data("{malformed".utf8).write(to: malformed)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: valid)

            let states = LockedArray<Bool>()
            let watcher = FocusModeWatcher(
                dndDirPath: fixtures.path, assertionsPath: assertions.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()
            defer { watcher.stop() }
            try #require(states.elements == [true])

            // Change the input outside both watched vnodes so only explicit reads and timers run.
            try FileManager.default.removeItem(at: assertions)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: malformed)
            watcher.checkNowForTesting()
            let remainsActive = expirations.contains(nil)
            func advance(to elapsed: TimeInterval) {
                if moveWallClockBack { clock.set(start.addingTimeInterval(elapsed - 5)) }
                scheduler.advance(to: start.addingTimeInterval(elapsed), drain: watcher.syncForTesting)
            }

            if moveWallClockBack {
                advance(to: 0.25) // Initial malformed-read retry.
                advance(to: 10.5) // The elapsed timer fires, but wall time is only +5.5s.
                advance(to: 10.75) // Its retry has also finished before the deadline.
                #expect(scheduler.pendingCount == (remainsActive ? 0 : 1))
                advance(to: 14.75)
            } else {
                advance(to: 7)
            }
            #expect(states.elements == [true])
            #expect(watcher.isFocusActive)

            if moveWallClockBack {
                advance(to: 15.5)
                advance(to: 15.75)
            } else {
                advance(to: 11)
            }
            #expect(watcher.isFocusActive == remainsActive)
            #expect(states.elements == (remainsActive ? [true] : [true, false]))
            #expect(scheduler.pendingCount == 0)
            advance(to: 25)
            #expect(states.elements == (remainsActive ? [true] : [true, false]))
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("A cancelled Focus callback cannot consume its replacement", arguments: [false, true])
    func focusIgnoresCancelledCallbacks(parseRetry: Bool) throws {
        try withTempDirectory { dir in
            let fixtures = dir.appendingPathComponent("DB")
            try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: false)
            let valid = fixtures.appendingPathComponent("Valid.json")
            let malformed = fixtures.appendingPathComponent("Malformed.json")
            let inactive = fixtures.appendingPathComponent("Inactive.json")
            let assertions = dir.appendingPathComponent("Assertions.json")
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let end = clock.now().timeIntervalSinceReferenceDate + 10
            let record = parseRetry ? "{}" :
                #"{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\#(end)}}"#
            try Data(#"{"data":[{"storeAssertionRecords":[\#(record)]}]}"#.utf8).write(to: valid)
            try Data("{malformed".utf8).write(to: malformed)
            try Data(#"{"data":[]}"#.utf8).write(to: inactive)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: valid)

            func pointAssertions(to fixture: URL) throws {
                try FileManager.default.removeItem(at: assertions)
                try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: fixture)
            }

            let states = LockedArray<Bool>()
            let watcher = FocusModeWatcher(
                dndDirPath: fixtures.path, assertionsPath: assertions.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()
            defer { watcher.stop() }
            try #require(states.elements == [true])
            if parseRetry {
                try pointAssertions(to: malformed)
                watcher.checkNowForTesting()
            }
            let staleAction = try #require(scheduler.nextOneShotAction())
            watcher.setSyncEnabled(false)
            watcher.setSyncEnabled(true)
            watcher.syncForTesting()
            try #require(scheduler.pendingCount == 1)

            try pointAssertions(to: inactive)
            staleAction()
            watcher.syncForTesting()
            #expect(states.elements == [true])
            #expect(scheduler.pendingCount == 1)

            scheduler.advance(by: parseRetry ? 0.25 : 10.5, drain: watcher.syncForTesting)
            #expect(states.elements == [true, false])
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("Malformed Focus payloads retain activity through retry; valid empty arrays clear it", arguments: [
        #"{"data":null}"#,
        #"{}"#,
        #"{"data":[{"storeAssertionRecords":[]},{"storeAssertionRecords":null}]}"#,
        #"{"data":[{"storeAssertionRecords":[{"assertionDetails":null}]}]}"#,
        #"{"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":null}}]}]}"#,
        #"{"data":[{"storeAssertionRecords":[{}]},{"storeAssertionRecords":null}]}"#
    ])
    func focusMalformedPayloadVersusEmptyArray(malformedJSON: String) throws {
        try withTempDirectory { dir in
            let fixtures = dir.appendingPathComponent("DB")
            try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: false)
            let active = fixtures.appendingPathComponent("Active.json")
            let malformed = fixtures.appendingPathComponent("Malformed.json")
            let empty = fixtures.appendingPathComponent("Empty.json")
            let assertions = dir.appendingPathComponent("Assertions.json")
            try Data(#"{"data":[{"storeAssertionRecords":[{"assertionDetails":{}}]}]}"#.utf8).write(to: active)
            try Data(malformedJSON.utf8).write(to: malformed)
            try Data(#"{"data":[{"storeAssertionRecords":[]}]}"#.utf8).write(to: empty)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: active)

            let clock = FakeClock()
            #expect(FocusModeWatcher.parseAssertionsData(Data(#"{"data":[]}"#.utf8), now: clock.now()) == .inactive)
            let scheduler = FakeScheduler(clock: clock)
            let states = LockedArray<Bool>()
            let watcher = FocusModeWatcher(
                dndDirPath: fixtures.path, assertionsPath: assertions.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()
            defer { watcher.stop() }
            try #require(states.elements == [true])

            try FileManager.default.removeItem(at: assertions)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: malformed)
            watcher.checkNowForTesting()
            #expect(watcher.isFocusActive)
            #expect(states.elements == [true])
            #expect(scheduler.pendingCount == 1)
            scheduler.advance(by: 0.25, drain: watcher.syncForTesting)
            #expect(watcher.isFocusActive)
            #expect(scheduler.pendingCount == 0)

            try FileManager.default.removeItem(at: assertions)
            try FileManager.default.createSymbolicLink(at: assertions, withDestinationURL: empty)
            watcher.checkNowForTesting()
            #expect(!watcher.isFocusActive)
            #expect(states.elements == [true, false])
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("StatSnapshot and the serial writer trim oversized logs at a complete line boundary")
    func statSnapshotAndLogRotation() throws {
        try withTempDirectory { dir in
            let logURL = dir.appendingPathComponent("dooray-board.log")
            let line = "[2026-12-03] 멀티바이트 로그 라인 테스트 ABCDEFGHIJKLMNOPQRSTUVWXYZ\n"
            let repeated = String(repeating: line, count: 40)
            try repeated.write(to: logURL, atomically: true, encoding: .utf8)

            let snapBefore = StatSnapshot.capture(path: logURL.path)
            #expect(snapBefore.exists)
            #expect(snapBefore.size > 500)
            #expect(snapBefore.inode != 0)

            let logger = ConsoleLogger(filePath: logURL.path, maxBytes: 500, keepBytes: 200)
            logger.flush()

            let snapAfter = StatSnapshot.capture(path: logURL.path)
            #expect(snapAfter.exists)
            #expect(snapAfter.size <= 500)
            let trimmed = try String(contentsOf: logURL, encoding: .utf8)
            #expect(trimmed.hasPrefix("[2026-12-03]"))
            #expect(trimmed.contains("event=rotated"))
            #expect(!trimmed.contains("\u{fffd}"))

            // offset == 0 must preserve first line
            let zeroOffsetURL = dir.appendingPathComponent("zero-offset.log")
            try "first-line\nsecond-line\n".write(to: zeroOffsetURL, atomically: true, encoding: .utf8)
            ConsoleLogger(filePath: zeroOffsetURL.path, maxBytes: 10, keepBytes: 1024).flush()
            let zeroContent = try String(contentsOf: zeroOffsetURL, encoding: .utf8)
            #expect(zeroContent == "first-line\nsecond-line\n")

            // offset > 0 with trailing newline only (newlineIndex + 1 == tailData.count) trims to empty
            let trailingOnlyURL = dir.appendingPathComponent("trailing-nl.log")
            try "01234567890123456789\n".write(to: trailingOnlyURL, atomically: true, encoding: .utf8)
            ConsoleLogger(filePath: trailingOnlyURL.path, maxBytes: 10, keepBytes: 8).flush()
            let trailingContent = try String(contentsOf: trailingOnlyURL, encoding: .utf8)
            #expect(trailingContent.split(separator: "\n").count == 1)
            #expect(trailingContent.contains("event=rotated"))
            #expect(!trailingContent.contains("6789"))
        }
    }

    @Test("GlobalHotKeyManager maps hotkeys and respects screen-lock and settings guards")
    func globalHotKeyGuards() {
        final class LockBox: @unchecked Sendable {
            var isLocked = false
        }
        let lockBox = LockBox()
        let settings = InMemorySettingsStore(initial: SettingsSnapshot(enableGlobalHotKeys: true))
        let manager = GlobalHotKeyManager(
            settingsStore: settings,
            logger: StubLogger(),
            isScreenLocked: { lockBox.isLocked }
        )

        let received = LockedArray<HotKeyAction>()
        manager.onAction = { received.append($0) }

        manager.dispatchHotKeyForTesting(id: 1)
        manager.dispatchHotKeyForTesting(id: 2)
        manager.dispatchHotKeyForTesting(id: 3)
        manager.dispatchHotKeyForTesting(id: 4)
        manager.dispatchHotKeyForTesting(id: 5)
        #expect(received.elements == [.toggleHideBoard, .togglePause, .clearBoard, .undoDismissed, .openTopPriorityRoom])

        lockBox.isLocked = true
        manager.dispatchHotKeyForTesting(id: 1)
        #expect(received.count == 5)

        lockBox.isLocked = false
        _ = settings.update { $0.enableGlobalHotKeys = false }
        manager.dispatchHotKeyForTesting(id: 2)
        #expect(received.count == 5)
    }

    @Test("MacWorkspaceAdapter conforms to WorkspacePort and reads accessibility motion input")
    func macWorkspaceAdapterConformance() {
        let adapter: any WorkspacePort = MacWorkspaceAdapter()
        let motion = adapter.accessibilityMotionInput()
        #expect(motion == AccessibilityMotionInput(
            reduceMotion: motion.reduceMotion,
            lowPowerMode: motion.lowPowerMode,
            increaseContrast: motion.increaseContrast,
            reduceTransparency: motion.reduceTransparency
        ))
        _ = adapter.isDoorayMessengerRunning()
    }

    @Test("Structured diagnostics preserve numeric room IDs and dotted codes but reject unsafe fields")
    func safeEventFields() {
        let event = LogEvent("thread-watcher", "filtered", level: .warning, fields: [
            "threadId": .id("1234567890123456789"), "seq": .number(21), "reason": "notFollowing",
            "title": .code("sensitive"), "memberId": .id("321"), "channelId": .id("45\nforged"),
            "request": .code("wss://example.invalid/?token=secret"), "token": "sensitive",
            "cookie": .code("SESSION=secret"), "state": .code("wrong\n[app] event=fake"),
            "bad key": "forged", "event": "overwritten", "level": "debug",
            "Authorization": "sensitive", "accessToken": "sensitive", "memberID": .number(4321),
            "operation": .code("private.example.invalid"), "other": .id("54321"),
        ])
        #expect(event.message == "[thread-watcher] level=warning event=filtered operation=private.example.invalid reason=notFollowing seq=21 threadId=1234567890123456789")
        let room = LogEvent("board", "accepted", fields: ["channelId": .id("42"), "threadId": .number(99)])
        #expect(room.message == "[board] level=info event=accepted channelId=42")
    }

    @Test("Status counts this run's deliveries without a room by the reason recorded")
    func roomlessDeliveryCounts() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("history.log")
            let logger = ConsoleLogger(filePath: file.path)
            logger.log("board", "accepted", fields: ["room": "unknownTitle", "source": "os"])
            logger.log("app", "started")
            logger.log("board", "accepted", fields: ["room": "unknownTitle", "source": "os", "coalesced": .bool(false)])
            logger.log("board", "accepted", fields: ["channelId": .id("101"), "source": "os"])
            logger.log("board", "accepted", fields: ["room": "sharedTitle", "source": "os"])
            logger.log("board", "accepted", fields: ["room": "unknownTitle", "source": "os"])
            logger.log("toast", "accepted", fields: ["room": "unknownTitle", "source": "os"])
            logger.log("board", "filtered", fields: ["room": "unknownTitle", "source": "os"])
            logger.flush()
            let run = ConsoleLogger.currentRun(at: file.path)
            #expect(run.fieldCounts(category: "board", event: "accepted", field: "room") == ["unknownTitle": 2, "sharedTitle": 1])
            #expect(run.fieldCounts(category: "toast", event: "accepted", field: "room") == ["unknownTitle": 1])
            #expect(run.fieldCounts(category: "board", "toast", event: "accepted", field: "room")
                == ["unknownTitle": 3, "sharedTitle": 1])
            #expect(ConsoleLogger.currentRun(at: file.path, runningPIDs: [])
                .fieldCounts(category: "board", event: "accepted", field: "room").isEmpty)
        }
    }

    @Test("Status separates server heartbeats from replies, ignores legacy lines, and does not cross launches")
    func latestLogEvents() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("history.log")
            try "[2026-01-01 12:00:00.000] [thread-socket] connected\n".write(to: file, atomically: false, encoding: .utf8)
            #expect(ConsoleLogger.latestEvents(at: file.path).isEmpty)
            let logger = ConsoleLogger(filePath: file.path)
            logger.log("thread-watcher", "detected", fields: ["threadId": .id("123")])
            logger.log("app", "started")
            logger.log("watcher", "status", fields: ["state": "watching"])
            logger.log("watcher", "notificationsDetected")
            logger.log("thread-socket", "connected")
            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("456"), "seq": .number(10)])
            logger.log("thread-socket", "pong", fields: ["count": .number(1)])
            logger.flush()
            let latest = ConsoleLogger.latestEvents(at: file.path)
            #expect(latest["thread-watcher"] == nil)
            #expect(latest["watcher"]?.hasSuffix("event=status state=watching") == true)
            #expect(latest["thread-socket-rx"]?.hasSuffix("event=channelLogCreate seq=10 threadId=456") == true)
            #expect(latest["thread-socket"]?.hasSuffix("event=pong count=1") == true)
        }
    }

    @Test("Status does not report a prior launch's socket state after a partial log write")
    func statusAfterPriorPartialLogLine() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("history.log")
            let oldLaunch = ConsoleLogger(filePath: file.path)
            oldLaunch.log("app", "started")
            oldLaunch.log("thread-socket", "connected")
            oldLaunch.flush()

            let tail = try FileHandle(forWritingTo: file)
            try tail.seekToEnd()
            let fragment = "[2026-01-01T12:00" + String(repeating: "0", count: 8192)
            try tail.write(contentsOf: Data(fragment.utf8))
            try tail.close()

            let newLaunch = ConsoleLogger(filePath: file.path)
            newLaunch.log("app", "started")
            newLaunch.log("watcher", "status", fields: ["state": "watching"])
            newLaunch.flush()

            let latest = ConsoleLogger.latestEvents(at: file.path)
            #expect(latest["watcher"]?.hasSuffix("event=status state=watching") == true)
            #expect(latest["thread-socket"] == nil)
            #expect(try !String(contentsOf: file, encoding: .utf8).contains(fragment))
        }
    }


    @Test("Log rotation under load keeps the latest complete record and limits file growth")
    func activeLogRotation() throws {
        try withTempDirectory { dir in
            let url = dir.appendingPathComponent("active.log")
            let logger = ConsoleLogger(filePath: url.path, maxBytes: 1024, keepBytes: 256)
            for i in 1...100 { logger.log("watcher", "status", fields: ["count": .number(i)]) }
            logger.flush()
            let contents = try String(contentsOf: url, encoding: .utf8)
            #expect(contents.utf8.count <= 1024)
            #expect(contents.contains("event=rotated"))
            #expect(ConsoleLogger.latestEvents(at: url.path)["watcher"]?.hasSuffix("count=100") == true)
        }
    }

    @Test("A failed open retries at most once per 30 seconds and never follows a replacement symlink")
    func logOpenRecovery() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("new/board.log")
            let other = dir.appendingPathComponent("other.log")
            let start = DispatchTime.now()
            let time = LockedBox(start)
            let logger = ConsoleLogger(filePath: file.path, retryClock: { time.value })
            logger.flush()
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
            time.value = start + .seconds(29)
            logger.log("thread-watcher", "detected", fields: ["threadId": .id("100")])
            logger.flush()
            #expect(!FileManager.default.fileExists(atPath: file.path))

            try "untouched".write(to: other, atomically: false, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
            time.value = start + .seconds(30)
            logger.log("thread-watcher", "detected", fields: ["threadId": .id("101")])
            logger.flush()
            #expect(try String(contentsOf: other, encoding: .utf8) == "untouched")
            try FileManager.default.removeItem(at: file)
            time.value = start + .seconds(59)
            logger.log("thread-watcher", "detected", fields: ["threadId": .id("102")])
            logger.flush()
            #expect(!FileManager.default.fileExists(atPath: file.path))

            time.value = start + .seconds(60)
            logger.log("thread-watcher", "detected", fields: ["threadId": .id("103")])
            logger.log("thread-watcher", "detected", fields: ["threadId": .id("104")])
            logger.flush()
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.split(separator: "\n").count == 3)
            #expect(text.contains("event=recovered"))
            #expect(text.contains("threadId=103\n"))
            #expect(text.hasSuffix("threadId=104\n"))
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test("An interrupted write does not splice a partial line into the recovered thread record")
    func logWriteRecovery() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            let start = DispatchTime.now()
            let time = LockedBox(start)
            let writes = LockedBox(0)
            let logger = ConsoleLogger(filePath: file.path, retryClock: { time.value }, write: { handle, data in
                let attempt = writes.withLock { $0 += 1; return $0 }
                if attempt == 2 {
                    try handle.write(contentsOf: data.prefix(10))
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try handle.write(contentsOf: data)
            })
            logger.log("app", "started")
            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("111")])
            logger.flush()
            time.value = start + .seconds(29)
            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("222")])
            logger.flush()
            #expect(writes.value == 2)
            time.value = start + .seconds(30)
            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("333"), "seq": .number(4)])
            logger.flush()
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains("event=started\n"))
            #expect(!text.contains("threadId=111") && !text.contains("threadId=222"))
            #expect(text.split(separator: "\n").filter { $0.contains("event=recovered") }.count == 1)
            #expect(ConsoleLogger.latestEvents(at: file.path)["thread-socket-rx"]?.hasSuffix("seq=4 threadId=333") == true)
        }
    }

    @Test("Status never uses a partial thread ID, even after logging recovers")
    func logPartialThreadID() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            let start = DispatchTime.now()
            let time = LockedBox(start)
            let logger = ConsoleLogger(filePath: file.path, retryClock: { time.value }, write: { handle, data in
                if String(decoding: data, as: UTF8.self).hasSuffix("threadId=123456\n") {
                    try handle.write(contentsOf: data.dropLast("456\n".utf8.count))
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try handle.write(contentsOf: data)
            })

            logger.log("app", "started")
            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("789"), "seq": .number(3)])
            logger.flush()
            let complete = try #require(ConsoleLogger.latestEvents(at: file.path)["thread-socket-rx"])

            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("123456"), "seq": .number(4)])
            logger.flush()
            #expect(ConsoleLogger.latestEvents(at: file.path)["thread-socket-rx"] == complete)

            time.value = start + .seconds(30)
            logger.log("watcher", "status", fields: ["state": "watching"])
            logger.flush()
            let recovered = ConsoleLogger.latestEvents(at: file.path)
            #expect(recovered["watcher"]?.hasSuffix("event=status state=watching") == true)
            #expect(recovered["thread-socket-rx"] == complete)
            #expect(try !String(contentsOf: file, encoding: .utf8).contains("threadId=123\n"))
        }
    }

    @Test func rotatedStatusUsesRunningAppLaunchTime() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            let logger = ConsoleLogger(filePath: file.path)
            logger.log("thread-socket", "connected")
            logger.flush()
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: []).isEmpty)
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [12], launchedAt: .distantFuture).isEmpty)
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [12], launchedAt: .distantPast)["thread-socket"]?.hasSuffix("event=connected") == true)
        }
    }

    @Test("Status retains current diagnostics after the clock moves behind launch and the marker ages out")
    func statusAfterClockRollback() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            let launchedAt = Date(timeIntervalSinceReferenceDate: 757_382_400)
            let pid: Int32 = 8101
            let boot = UUID()
            let launch = ConsoleLogger.LaunchContext(bootSession: boot, pid: pid, startTicks: 200)
            let reusedPID = ConsoleLogger.LaunchContext(bootSession: boot, pid: pid, startTicks: 100)
            let previousBoot = ConsoleLogger.LaunchContext(bootSession: UUID(), pid: pid, startTicks: 200)
            let logger = ConsoleLogger(filePath: file.path, launchContext: launch)
            logger.log(LogEvent("app", "started", fields: ["pid": .number(pid)]), at: launchedAt)
            logger.log(LogEvent("watcher", "status"), at: launchedAt)
            logger.flush()

            let tail = try FileHandle(forWritingTo: file)
            try tail.seekToEnd()
            let filler = String(repeating: "x", count: 512 * 1024)
            let untagged = "[2025-01-02T00:00:00.000Z] [thread-socket-rx] level=info event=legacy"
            try tail.write(contentsOf: Data("\(filler)\n\(untagged)\n".utf8))
            try tail.close()

            let later = launchedAt.addingTimeInterval(86_400)
            let reused = ConsoleLogger(filePath: file.path, launchContext: reusedPID)
            reused.log(LogEvent("thread-watcher", "detected"), at: later)
            reused.flush()
            let previous = ConsoleLogger(filePath: file.path, launchContext: previousBoot)
            previous.log(LogEvent("dooray-log", "started"), at: later)
            previous.flush()
            logger.log(LogEvent("thread-socket", "connected"), at: launchedAt.addingTimeInterval(-2))
            logger.log(LogEvent("read-sync", "directoryLoaded", fields: ["rooms": .number(7)]),
                       at: launchedAt.addingTimeInterval(-1))
            logger.flush()

            let latest = ConsoleLogger.currentRun(at: file.path, launches: [launch]).latestEvents
            #expect(latest["thread-socket"]?.hasSuffix("event=connected") == true)
            #expect(latest["read-sync"]?.hasSuffix("event=directoryLoaded rooms=7") == true)
            #expect(latest["watcher"] == nil) // This run's older record is beyond the 512 KiB limit.
            #expect(latest["thread-watcher"] == nil) // Same PID, earlier launch in this boot.
            #expect(latest["dooray-log"] == nil) // Same PID and start ticks, previous boot.
            #expect(latest["thread-socket-rx"] == nil) // Future-dated legacy record.
            #expect(ConsoleLogger.currentRun(at: file.path, launches: []).latestEvents.isEmpty)
        }
    }

    @Test("Status rejects an older launch marker for a reused PID")
    func statusRejectsReusedPID() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            let previousLog = """
            [2001-01-01T00:00:00.000Z] [app] level=info event=started pid=8101
            [2001-01-01T00:00:01.000Z] [thread-socket] level=info event=connected

            """
            try previousLog.write(to: file, atomically: true, encoding: .utf8)

            let launchedAt = Date(timeIntervalSinceReferenceDate: 757_382_400.0014)
            let current = ConsoleLogger(filePath: file.path, retryClock: { .now() }, write: { _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            })
            current.log("app", "started", fields: ["pid": .number(8101)])
            current.flush()

            let previous = ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8101], launchedAt: .distantPast)
            try #require(previous["thread-socket"]?.hasSuffix("event=connected") == true)
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8102], launchedAt: launchedAt).isEmpty)
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8101], launchedAt: launchedAt).isEmpty)
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8101]).isEmpty)

            let currentLog = """
            [2025-01-01T00:00:00.001Z] [app] level=info event=started pid=8101
            [2025-01-01T00:00:01.000Z] [watcher] level=info event=status state=watching

            """
            try (previousLog + currentLog).write(to: file, atomically: true, encoding: .utf8)
            let recovered = ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8101], launchedAt: launchedAt)
            #expect(recovered["watcher"]?.hasSuffix("state=watching") == true)
            #expect(recovered["thread-socket"] == nil)
        }
    }

    @Test("Status excludes the previous launch after a startup write failure", arguments: [false, true])
    func logStartupWriteRecovery(shortWrite: Bool) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            do {
                let previous = ConsoleLogger(filePath: file.path)
                previous.log("app", "started", fields: ["pid": .number(8101)])
                previous.log("thread-socket", "connected")
                previous.flush()
                try #require(ConsoleLogger.latestEvents(at: file.path)["thread-socket"]?.hasSuffix("event=connected") == true)
            }

            let launchedAt = Date.now
            let start = DispatchTime.now()
            let time = LockedBox(start)
            let writes = LockedBox(0)
            let current = ConsoleLogger(filePath: file.path, retryClock: { time.value }, write: { handle, data in
                let attempt = writes.withLock { $0 += 1; return $0 }
                if attempt <= 2 {
                    if shortWrite { try handle.write(contentsOf: data.dropLast()) }
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try handle.write(contentsOf: data)
            })
            current.log("app", "started", fields: ["pid": .number(8102)])
            current.flush()
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8102], launchedAt: launchedAt)["thread-socket"] == nil)

            time.value = start + .seconds(30)
            current.log("thread-socket", "retryDropped")
            current.flush()
            #expect(ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8102], launchedAt: launchedAt)["thread-socket"] == nil)

            time.value = start + .seconds(60)
            current.log("watcher", "status", fields: ["state": "watching"])
            current.flush()
            let recovered = ConsoleLogger.latestEvents(at: file.path, runningPIDs: [8102], launchedAt: launchedAt)
            #expect(recovered["watcher"]?.hasSuffix("event=status state=watching") == true)
            #expect(recovered["thread-socket"] == nil)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.split(separator: "\n").filter { $0.contains("event=started pid=") }.count == 2)
            #expect(text.split(separator: "\n").filter { $0.hasSuffix("event=recovered") }.count == 1)
        }
    }

    @Test("File logging is private, serial, flushed, and never follows a symbolic link")
    func privateLogFile() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("board.log")
            try "older\n".write(to: file, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            let logger = ConsoleLogger(filePath: file.path)
            logger.log("app", "started")
            logger.log("thread-socket-rx", "channelLogCreate", fields: ["threadId": .id("007"), "seq": .number(3)])
            logger.flush()
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.hasPrefix("older\n"))
            #expect(text.split(separator: "\n").count == 3)
            #expect(text.hasSuffix("[thread-socket-rx] level=info event=channelLogCreate seq=3 threadId=007\n"))
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            let link = dir.appendingPathComponent("link.log")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            let other = ConsoleLogger(filePath: link.path)
            other.log("app", "blocked")
            other.flush()
            #expect(try String(contentsOf: file, encoding: .utf8) == text)
        }
    }

    @Test("AppleIntelligenceSummarizer.buildPrompt formats room title, chronological messages, and attachments")
    func appleIntelligencePromptBuilder() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let att = NotificationAttachment(title: "릴리즈 체크리스트", text: "스테이징 검증 완료", titleLink: nil, colorHex: nil)
        let oldest = DoorayNotification(
            recId: 1,
            title: "릴리즈 준비방",
            subtitle: nil,
            body: "김개발: PR 올렸습니다",
            sender: "김개발",
            cleanBody: "PR 올렸습니다",
            priority: .group,
            deliveredDate: base,
            isTest: false,
            channelId: "ch1"
        )
        let newest = DoorayNotification(
            recId: 2,
            title: "릴리즈 준비방",
            subtitle: nil,
            body: "이리드: 첨부 확인 부탁",
            sender: "이리드",
            cleanBody: "첨부 확인 부탁",
            priority: .mention,
            deliveredDate: base.addingTimeInterval(30),
            isTest: false,
            channelId: "ch1",
            attachment: att
        )
        let card = ChannelCard(channelId: "ch1", title: "릴리즈 준비방", messages: [newest, oldest])
        let prompt = AppleIntelligenceSummarizer.buildPrompt(for: card)
        #expect(prompt.contains("대화방: 릴리즈 준비방"))
        #expect(prompt.contains("- 김개발: PR 올렸습니다"))
        #expect(prompt.contains("- 이리드: 첨부 확인 부탁 [첨부: 릴리즈 체크리스트 / 스테이징 검증 완료]"))
        let oldestRange = prompt.range(of: "김개발")
        let newestRange = prompt.range(of: "이리드")
        #expect(oldestRange != nil && newestRange != nil && oldestRange!.lowerBound < newestRange!.lowerBound)
    }

    @Test("ServiceManagementLoginItemManager maps SMAppService.Status and validates bundle location")
    func serviceManagementLoginItemManager() throws {
        #expect(ServiceManagementLoginItemManager.mapSMStatus(.notRegistered) == .notRegistered)
        #expect(ServiceManagementLoginItemManager.mapSMStatus(.enabled) == .enabled)
        #expect(ServiceManagementLoginItemManager.mapSMStatus(.requiresApproval) == .requiresApproval)
        #expect(ServiceManagementLoginItemManager.mapSMStatus(.notFound) == .notFound)

        try withTempDirectory { dir in
            let mgrWithoutPlist = ServiceManagementLoginItemManager(
                bundlePath: "/Applications/DoorayBoard.app",
                homeDirectory: "/Users/tester",
                launchAgentsDir: dir.path
            )
            #expect(mgrWithoutPlist.locationState == .eligible)
            #expect(mgrWithoutPlist.legacyLaunchAgentPath == nil)

            let dmgMgr = ServiceManagementLoginItemManager(
                bundlePath: "/Volumes/DoorayBoard/DoorayBoard.app",
                homeDirectory: "/Users/tester",
                launchAgentsDir: dir.path
            )
            #expect(dmgMgr.locationState == .mountedVolume)
        }
    }

    @Test("Only a usable legacy plist counts as configured startup, even without an active job")
    func r4LegacyLoginItemFixture() throws {
        try withTempDirectory { home in
            let bundle = home.appendingPathComponent("Applications/DoorayBoard.app")
            let executable = bundle.appendingPathComponent("Contents/MacOS/DoorayBoard")
            let agents = home.appendingPathComponent("Library/LaunchAgents")
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let plist = agents.appendingPathComponent("\(AppConstants.bundleID).plist")
            let manager = ServiceManagementLoginItemManager(bundlePath: bundle.path, homeDirectory: home.path)
            try #require(manager.locationState == .eligible)

            func menuState() -> LoginItemMenuState {
                LoginItemPolicy.menuState(
                    status: .notRegistered,
                    location: manager.locationState,
                    hasLegacyStartupConfiguration: manager.legacyLaunchAgentPath != nil
                )
            }

            let valid = try PropertyListSerialization.data(fromPropertyList: [
                "Label": AppConstants.bundleID,
                "ProgramArguments": [executable.path],
                "RunAtLoad": true,
                "KeepAlive": true,
                "LimitLoadToSessionType": "Aqua",
            ], format: .xml, options: 0)
            try valid.write(to: plist)
            #expect(menuState().isChecked)

            // None of these fixtures is registered with launchd; only their startup configuration differs.
            let startupCases: [(name: String, triggers: [String: Any], configured: Bool)] = [
                ("no startup triggers", [:], false),
                ("startup triggers explicitly off", ["RunAtLoad": false, "KeepAlive": false], false),
                ("RunAtLoad only", ["RunAtLoad": true], true),
                ("KeepAlive only", ["KeepAlive": true], true),
                ("SuccessfulExit implies startup", ["KeepAlive": ["SuccessfulExit": true]], true),
                ("inverse SuccessfulExit still implies startup", ["KeepAlive": ["SuccessfulExit": false]], true),
                ("PathState can start the job after load", ["KeepAlive": ["PathState": [executable.path: true]]], true),
                ("PathState does not require initial demand", [
                    "KeepAlive": ["AfterInitialDemand": true, "PathState": [executable.path: false]],
                ], true),
                ("empty KeepAlive dictionary", ["KeepAlive": [String: Any]()], false),
                ("unknown KeepAlive condition", ["KeepAlive": ["UnknownCondition": true]], false),
                ("NetworkState is no longer implemented", ["KeepAlive": ["NetworkState": true]], false),
                ("initial demand is not a startup trigger", ["KeepAlive": ["AfterInitialDemand": true]], false),
                ("empty PathState", ["KeepAlive": ["PathState": [String: Any]()]], false),
                ("malformed PathState condition", ["KeepAlive": ["PathState": [executable.path: 1]]], false),
                ("malformed SuccessfulExit condition", ["KeepAlive": ["SuccessfulExit": 1]], false),
                ("malformed numeric flags", ["RunAtLoad": 1, "KeepAlive": 1], false),
            ]
            for fixture in startupCases {
                var job: [String: Any] = [
                    "Label": AppConstants.bundleID,
                    "ProgramArguments": [executable.path],
                ]
                for (key, value) in fixture.triggers { job[key] = value }
                try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)

                #expect((manager.legacyLaunchAgentPath != nil) == fixture.configured, "\(fixture.name): configured legacy startup")
                #expect(menuState().isChecked == fixture.configured, "\(fixture.name): automatic startup checkbox")
            }

            try Data().write(to: plist)
            #expect(!menuState().isChecked, "zero-byte plist")

            let invalid = try PropertyListSerialization.data(fromPropertyList: [
                "Label": AppConstants.bundleID,
                "RunAtLoad": true,
            ], format: .xml, options: 0)
            try invalid.write(to: plist)
            #expect(!menuState().isChecked, "plist without a program")

            let alias = home.appendingPathComponent("executable-alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: executable)
            func writeJob(label: String = AppConstants.bundleID, program: String, argv0: String) throws {
                let data = try PropertyListSerialization.data(fromPropertyList: [
                    "Label": label, "Program": program, "ProgramArguments": [argv0], "RunAtLoad": true,
                ], format: .xml, options: 0)
                try data.write(to: plist)
            }
            try writeJob(program: alias.path, argv0: "custom-name")
            #expect(menuState().isChecked)

            try writeJob(program: "/bin/sh", argv0: executable.path)
            #expect(!menuState().isChecked, "Program overrides argv[0]")

            try writeJob(label: "other.job", program: executable.path, argv0: executable.path)
            #expect(!menuState().isChecked, "filename alone is not the job's label")

            try writeJob(program: executable.path, argv0: executable.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: executable.path)
            #expect(!menuState().isChecked, "the configured app must be executable")
        }
    }

    @Test("GitHubReleaseUpdater checks latest releases offline via StubURLProtocol and rejects checksum mismatches and non-/Applications paths")
    func gitHubReleaseUpdaterOfflineFlows() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)

        let host = "updater.example.com"
        let sumsURL = "https://updater.example.com/downloads/SHA256SUMS.txt"
        let dmgURL = "https://updater.example.com/downloads/DoorayBoard-1.12.0-universal.dmg"
        let latestURL = "https://updater.example.com/repos/DdangJin/dooray-board/releases/latest"

        StubURLProtocol.register(host: host) { request in
            let urlStr = request.url?.absoluteString ?? ""
            if urlStr == latestURL {
                let json = """
                {
                  "tag_name": "v1.12.0",
                  "html_url": "https://updater.example.com/releases/tag/v1.12.0",
                  "body": "v1.12.0",
                  "draft": false,
                  "prerelease": false,
                  "assets": [
                    { "name": "DoorayBoard-1.12.0-universal.dmg", "browser_download_url": "\(dmgURL)" },
                    { "name": "SHA256SUMS.txt", "browser_download_url": "\(sumsURL)" }
                  ]
                }
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(json.utf8))
            }
            if urlStr == sumsURL {
                let sums = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  DoorayBoard-1.12.0-universal.dmg\n"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(sums.utf8))
            }
            if urlStr == dmgURL {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data("corrupted-dmg-bytes".utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }
        defer { StubURLProtocol.unregister(host: host) }

        let ineligibleUpdater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://updater.example.com")!,
            allowedHosts: [host],
            currentVersion: "1.11.0",
            bundlePath: "/Volumes/DoorayBoard/DoorayBoard.app",
            homeDirectory: "/Users/tester",
            session: session
        )
        #expect(ineligibleUpdater.inPlaceInstallRefusal == .notEligibleBundlePath)

        let checked: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            ineligibleUpdater.checkLatestRelease { result in
                cont.resume(returning: result)
            }
        }
        guard case .success(let release?) = checked else {
            Issue.record("Expected release from offline check, got \(checked)")
            return
        }
        #expect(release.version == "1.12.0")

        let blockedInstall: Result<AppUpdateInstallResult, AppUpdateError> = await withCheckedContinuation { cont in
            ineligibleUpdater.installUpdate(release: release) { result in
                cont.resume(returning: result)
            }
        }
        #expect(blockedInstall == .failure(.notEligibleBundlePath))

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let applications = home.appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        let eligibleUpdater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://updater.example.com")!,
            allowedHosts: [host],
            currentVersion: "1.11.0",
            bundlePath: applications.appendingPathComponent("DoorayBoard.app").path,
            homeDirectory: home.path,
            session: session
        )
        #expect(eligibleUpdater.inPlaceInstallRefusal == nil)

        let mismatchInstall: Result<AppUpdateInstallResult, AppUpdateError> = await withCheckedContinuation { cont in
            eligibleUpdater.installUpdate(release: release) { result in
                cont.resume(returning: result)
            }
        }
        #expect(mismatchInstall == .failure(.checksumMismatch))

        // Redirect safety & oversized SHA256SUMS cap
        #expect(GitHubReleaseUpdater.shouldFollowRedirect(to: URL(string: "https://objects.githubusercontent.com/artifact")))
        #expect(!GitHubReleaseUpdater.shouldFollowRedirect(to: URL(string: "http://github.com/downgrade")))
        #expect(!GitHubReleaseUpdater.shouldFollowRedirect(to: URL(string: "https://untrusted.example.invalid/evil")))

        let oversizedSumsHost = "oversize.example.com"
        StubURLProtocol.register(host: oversizedSumsHost) { request in
            let big = Data(repeating: 0x61, count: GitHubReleaseUpdater.maxChecksumsBytes + 1)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, big)
        }
        defer { StubURLProtocol.unregister(host: oversizedSumsHost) }
        let oversizedRelease = AppReleaseInfo(
            tagName: "v1.12.0",
            version: "1.12.0",
            releasePageURL: URL(string: "https://oversize.example.com/releases/tag/v1.12.0")!,
            dmgDownloadURL: URL(string: "https://oversize.example.com/app.dmg")!,
            dmgFilename: "app.dmg",
            sha256SumsURL: URL(string: "https://oversize.example.com/SHA256SUMS.txt")!
        )
        let oversizeUpdater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://oversize.example.com")!,
            allowedHosts: [oversizedSumsHost],
            currentVersion: "1.11.0",
            bundlePath: "/Applications/DoorayBoard.app",
            homeDirectory: "/Users/tester",
            session: session
        )
        let oversizeResult: Result<AppUpdateInstallResult, AppUpdateError> = await withCheckedContinuation { cont in
            oversizeUpdater.installUpdate(release: oversizedRelease) { cont.resume(returning: $0) }
        }
        #expect(oversizeResult == .failure(.invalidResponse))
    }

    @Test("GitHubReleaseUpdater follows the published latest release without offering downgrades")
    func gitHubReleaseUpdaterFollowsLatestRelease() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let host = "latest-release.example.com"
        defer { StubURLProtocol.unregister(host: host) }

        let updater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://\(host)")!,
            allowedHosts: [host],
            currentVersion: "1.2.4",
            session: session
        )
        func check(tag: String) async throws -> AppReleaseInfo? {
            StubURLProtocol.register(host: host) { request in
                #expect(request.url?.path == "/repos/DdangJin/dooray-board/releases/latest")
                let json = """
                {
                  "tag_name": "\(tag)",
                  "html_url": "https://\(host)/releases/tag/\(tag)",
                  "draft": false,
                  "prerelease": false,
                  "assets": []
                }
                """
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
            let result: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { continuation in
                updater.checkLatestRelease { continuation.resume(returning: $0) }
            }
            return try result.get()
        }
        #expect(try await check(tag: "v1.10.0")?.version == "1.10.0")
        #expect(try await check(tag: "v1.2.3") == nil)
    }

    @Test("GitHubReleaseUpdater caches ETag across HTTP 304 Not Modified and surfaces friendly rate-limit errors on HTTP 403")
    func gitHubReleaseUpdaterETag304AndRateLimit() async {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0
            func next() -> Int {
                lock.withLock {
                    callCount += 1
                    return callCount
                }
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let host = "etag.example.com"
        let box = CounterBox()

        StubURLProtocol.register(host: host) { request in
            let step = box.next()
            if step == 1 || step == 3 {
                let version = step == 1 ? "1.12.0" : "1.13.0"
                let json = """
                {
                  "tag_name": "v\(version)",
                  "html_url": "https://etag.example.com/releases/tag/v\(version)",
                  "draft": false,
                  "prerelease": false,
                  "assets": []
                }
                """
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: step == 1 ? ["ETag": "\"v1.12.0-etag\""] : nil
                )!
                return (resp, Data(json.utf8))
            }
            if step == 2 {
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == "\"v1.12.0-etag\"")
            } else {
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == nil)
            }
            if step == 2 || step == 4 {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: nil,
                headerFields: ["X-RateLimit-Remaining": "0"]
            )!
            return (resp, Data())
        }
        defer { StubURLProtocol.unregister(host: host) }

        let updater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://etag.example.com")!,
            allowedHosts: [host],
            currentVersion: "1.11.0",
            session: session
        )

        let first: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            updater.checkLatestRelease { cont.resume(returning: $0) }
        }
        guard case .success(let rel1?) = first else {
            Issue.record("Expected release on initial 200")
            return
        }
        #expect(rel1.version == "1.12.0")

        let second: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            updater.checkLatestRelease { cont.resume(returning: $0) }
        }
        guard case .success(let rel2?) = second else {
            Issue.record("Expected cached release on 304")
            return
        }
        #expect(rel2 == rel1)

        let third: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            updater.checkLatestRelease { cont.resume(returning: $0) }
        }
        guard case .success(let rel3?) = third else {
            Issue.record("Expected release on 200 without ETag")
            return
        }
        #expect(rel3.version == "1.13.0")

        let fourth: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            updater.checkLatestRelease { cont.resume(returning: $0) }
        }
        #expect(fourth == .failure(.invalidResponse))

        let fifth: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            updater.checkLatestRelease { cont.resume(returning: $0) }
        }
        guard case .failure(.network(let msg)) = fifth else {
            Issue.record("Expected network error on rate limit, got \(fifth)")
            return
        }
        #expect(msg.contains("한도 초과"))

        // Oversized metadata payload (> maxMetadataBytes) must be rejected cleanly
        let bigMetaHost = "bigmeta.example.com"
        StubURLProtocol.register(host: bigMetaHost) { request in
            let big = Data(repeating: 0x7b, count: GitHubReleaseUpdater.maxMetadataBytes + 1)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, big)
        }
        defer { StubURLProtocol.unregister(host: bigMetaHost) }
        let bigMetaUpdater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://bigmeta.example.com")!,
            allowedHosts: [bigMetaHost],
            currentVersion: "1.11.0",
            session: session
        )
        let bigMetaResult: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { cont in
            bigMetaUpdater.checkLatestRelease { cont.resume(returning: $0) }
        }
        #expect(bigMetaResult == .failure(.invalidResponse))
    }

    @Test("Milestone 8: ConsoleLogger.flush and FocusModeWatcher FileEventMonitor detect in-place assertions update")
    func loggerFlushAndFocusFileMonitor() throws {
        let logger = ConsoleLogger()
        logger.log("test", "buffered")
        logger.flush()

        try withTempDirectory { dir in
            let assertionsPath = dir.appendingPathComponent("Assertions.json").path
            FileManager.default.createFile(atPath: assertionsPath, contents: Data("{\"data\":[]}".utf8))

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_280_000))
            let scheduler = FakeScheduler(clock: clock)
            let watcher = FocusModeWatcher(
                dndDirPath: dir.path,
                assertionsPath: assertionsPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let stateChanges = LockedArray<Bool>()
            let becameActive = DispatchSemaphore(value: 0)
            watcher.onFocusStateChanged = { active in
                stateChanges.append(active)
                if active { becameActive.signal() }
            }
            watcher.start()
            defer { watcher.stop() }
            watcher.syncForTesting()
            #expect(!watcher.isFocusActive)

            let activeJSON = """
            {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(clock.now().addingTimeInterval(600).timeIntervalSinceReferenceDate)}}]}]}
            """
            try Data(activeJSON.utf8).write(to: URL(fileURLWithPath: assertionsPath))
            let deadline = Date().addingTimeInterval(30)
            while becameActive.wait(timeout: .now()) != .success && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            #expect(watcher.isFocusActive)
            #expect(stateChanges.elements.contains(true))
        }
    }
}
