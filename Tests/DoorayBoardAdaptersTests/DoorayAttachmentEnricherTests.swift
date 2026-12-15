@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayAttachmentEnricher Parity & Offline HTTP")
struct DoorayAttachmentEnricherTests {
    @Test("Only matching, recent media from the right channel can supply a preview")
    func mediaRoutes() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let ms = date.timeIntervalSince1970 * 1000
        let sticker: [String: Any] = [
            "type": 5, "sentAt": ms, "channelId": "12",
            "text": #"{"prefixUrl":"https://example.invalid/","stickerPackId":16,"stickerId":"01"}"#,
        ]
        let photo: [String: Any] = [
            "type": 4, "sentAt": ms - 500, "file": ["id": "34", "mimeType": "image/png"],
        ]
        func path(_ logs: [[String: Any]], _ body: String) -> String? {
            let item = NotificationClassifier.makeNotification(
                recId: 1, title: "테스트", subtitle: nil, body: body, deliveredDate: date,
                isTest: false, channelId: "12", rule: MentionRule(keywords: [])
            )
            return MediaPreview.path(in: logs, for: item, channelId: "12")
        }
        let body = "스티커를 전송했습니다."
        #expect(path([photo, sticker], body) == "/messenger/v1/api/stickers/16/01?size=large")
        #expect(path([sticker, photo], "이미지를 전송했습니다.") == "/messenger/v2/api/channel/12/file/34")
        #expect(path([sticker], "스티커를 전송했습니다. 확인 부탁드립니다.") == nil)
        for change: [String: Any] in [
            ["channelId": "99"], ["sentAt": ms - 60_000], ["type": 1],
            ["text": #"{"stickerPackId":16,"stickerId":"../01"}"#],
        ] {
            #expect(path([sticker.merging(change) { $1 }], body) == nil)
        }
        #expect(MediaPreview.validatedImage(Data("not an image".utf8)) == nil)
        let animation = Data(base64Encoded: "R0lGODlhDAAMAPAAAP8A/wAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQADAAAACwAAAAADAAMAAACCoSPqcvtD6OclBUAIfkEAAwAAAAsAAAAAAwADACAAIAAAAAAAgqEj6nL7Q+jnJQVADs=")!
        #expect(MediaPreview.validatedImage(animation) == animation)
    }

    private struct StubDeepLinkResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    @Test("candidateCookieHosts handles dooray SSO, private multi-level, public suffix block, nil and invalid hosts")
    func candidateCookieHosts() {
        // PARITY_MATRIX §1.3 L188-208 (7 assertions)
        #expect(
            DoorayAttachmentEnricher.candidateCookieHosts(for: "acme.dooray.com")
                == [".acme.dooray.com", "acme.dooray.com", ".dooray.com"]
        )
        #expect(
            DoorayAttachmentEnricher.candidateCookieHosts(for: "beta.gov-dooray.com")
                == [".beta.gov-dooray.com", "beta.gov-dooray.com", ".gov-dooray.com"]
        )
        #expect(
            DoorayAttachmentEnricher.candidateCookieHosts(for: "chat.corp.example.com")
                == [".chat.corp.example.com", "chat.corp.example.com", ".corp.example.com", ".example.com"]
        )
        let coKrHosts = DoorayAttachmentEnricher.candidateCookieHosts(for: "chat.corp.co.kr")
        #expect(coKrHosts.contains(".corp.co.kr"))
        #expect(!coKrHosts.contains(".co.kr"))
        #expect(DoorayAttachmentEnricher.candidateCookieHosts(for: nil).isEmpty)
        #expect(DoorayAttachmentEnricher.candidateCookieHosts(for: "bad host!").isEmpty)
    }

    @Test("extractAttachment handles fields, pretext, fallback, mention normalization, extraCount, and whitespace-only")
    func extractAttachmentParity() {
        let enricher = DoorayAttachmentEnricher()

        // PARITY_MATRIX §1.10 L894-898 (5 assertions)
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
        #expect(attMulti?.title == "플랫폼개발팀/412: v1.9.0 릴리즈")
        #expect(attMulti?.text == "@김개발 승인 요청\n\n확인 부탁")
        #expect(attMulti?.titleLink == "https://example.dooray.com/project/tasks/412")
        #expect(attMulti?.colorHex == "#ff9f0a")
        #expect(attMulti?.extraCount == 2)

        // PARITY_MATRIX §1.10 L913-922 (4 assertions)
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
        #expect(attFields?.title == "배포 파이프라인 결과")
        #expect(attFields?.text == "상태: 성공\n배포 완료")

        let fallbackLog: [String: Any] = [
            "attachments": [
                ["fallback": "  Jenkins Job #99 passed  "],
            ],
        ]
        #expect(enricher.extractAttachment(from: fallbackLog)?.text == "Jenkins Job #99 passed")
        #expect(enricher.extractAttachment(from: ["attachments": [["title": "   ", "text": ""]]]) == nil)
    }

    @Test("matchAttachment honors 120s window, normalized mention match, 15s empty-text fallback, and mismatch rejection")
    func matchAttachmentParity() {
        let enricher = DoorayAttachmentEnricher()
        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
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

        // PARITY_MATRIX §1.10 L946-969 (4 assertions)
        let notifMentionMatch = DoorayNotification(
            recId: 1,
            title: "Dooray! News",
            subtitle: nil,
            body: "Dooray! News: @김개발 프로덕션 배포 확인",
            sender: "Dooray! News",
            cleanBody: "@김개발 프로덕션 배포 확인",
            priority: .bot,
            deliveredDate: baseTime,
            isTest: false
        )
        #expect(enricher.matchAttachment(in: logs, for: notifMentionMatch)?.title == "배포 승인")

        let expiredOnlyLogs: [[String: Any]] = [
            [
                "sentAt": baseMs - 180_000.0,
                "text": "오래된 로그",
                "attachments": [["title": "180초 이전", "text": "만료"]],
            ],
        ]
        let notifTooOld = DoorayNotification(
            recId: 2,
            title: "Dooray! News",
            subtitle: nil,
            body: "오래된 로그",
            cleanBody: "오래된 로그",
            priority: .bot,
            deliveredDate: baseTime,
            isTest: false
        )
        #expect(enricher.matchAttachment(in: expiredOnlyLogs, for: notifTooOld) == nil)

        let notifForEmptyLogText = DoorayNotification(
            recId: 3,
            title: "GitHub Bot",
            subtitle: nil,
            body: "새 이벤트 알림",
            cleanBody: "새 이벤트 알림",
            priority: .bot,
            deliveredDate: baseTime,
            isTest: false
        )
        #expect(enricher.matchAttachment(in: logs, for: notifForEmptyLogText)?.title == "빈 본문 첨부")

        let notifMismatchedNonEmpty = DoorayNotification(
            recId: 4,
            title: "GitHub Bot",
            subtitle: nil,
            body: "완전히 다른 메시지",
            cleanBody: "완전히 다른 메시지",
            priority: .bot,
            deliveredDate: baseTime,
            isTest: false
        )
        let onlyNonEmptyLogs: [[String: Any]] = [
            [
                "sentAt": baseMs - 3_000.0,
                "text": "빌드 성공 로그",
                "attachments": [["title": "잘못된 매칭", "text": "이건 붙으면 안 됨"]],
            ],
        ]
        #expect(enricher.matchAttachment(in: onlyNonEmptyLogs, for: notifMismatchedNonEmpty) == nil)
    }

    @Test("In-memory SQLite cookie lookup supports SSO parent fallback, exact-host priority, domain isolation, and 0 temp files")
    func cookieLookupParityAndZeroTempFiles() throws {
        try withTempDirectory { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'sso-parent-token', 200, 100);")
            }

            let logger = StubLogger()
            let ssoEnricher = DoorayAttachmentEnricher(cookieDBPath: cookieDB, logger: logger)
            // PARITY_MATRIX §1.10 L983-986 (4 assertions)
            #expect(ssoEnricher.readSessionCookieForTesting(host: "alpha.dooray.com") == "sso-parent-token")
            #expect(ssoEnricher.readSessionCookieForTesting(host: "beta.dooray.com") == "sso-parent-token")
            #expect(ssoEnricher.readSessionCookieForTesting(host: "unrelated.example.org") == nil)
            #expect(ssoEnricher.readSessionCookieForTesting(host: nil) == nil)

            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.alpha.dooray.com', 'SESSION', 'tenant-exact-token', 150, 100);")
            }
            let freshEnricher = DoorayAttachmentEnricher(cookieDBPath: cookieDB, logger: logger)
            // PARITY_MATRIX §1.10 L992-993 (2 assertions)
            #expect(freshEnricher.readSessionCookieForTesting(host: "alpha.dooray.com") == "tenant-exact-token")
            #expect(freshEnricher.readSessionCookieForTesting(host: "beta.dooray.com") == "sso-parent-token")

            // Zero temp files written beside Cookies
            let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(contents == ["Cookies"])
            // SESSION cookie value NEVER appears in logs
            #expect(!logger.messages.contains { $0.contains("sso-parent-token") || $0.contains("tenant-exact-token") })
        }
    }

    @Test("Offline HTTP 200, 302 redirect cache invalidation, 401/403 cache invalidation, and 1.0s retry via StubURLProtocol")
    func offlineHTTPFlowsAndRetry() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'secret-token-v1', 100, 100);")
            }

            let host = "mock-\(UUID().uuidString.lowercased()).dooray.com"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let logger = StubLogger()

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config, delegate: NoRedirectTestDelegate(), delegateQueue: nil)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: scheduler,
                logger: logger,
                callbackQueue: nil
            )

            final class MockServerState: @unchecked Sendable {
                private let lock = NSLock()
                private var _phase = 0
                private var _seenCookies: [String] = []

                func setPhase(_ value: Int) {
                    lock.withLock { _phase = value }
                }

                func nextRequest(cookieHeader: String) -> Int {
                    lock.withLock {
                        _seenCookies.append(cookieHeader)
                        let current = _phase
                        if current == 0 { _phase = 1 }
                        return current
                    }
                }

                func seenCookies() -> [String] {
                    lock.withLock { _seenCookies }
                }
            }

            let baseTime = clock.now()
            let baseMs = baseTime.timeIntervalSince1970 * 1000.0
            let serverState = MockServerState()

            StubURLProtocol.register(host: host) { request in
                let cookieHeader = request.value(forHTTPHeaderField: "Cookie") ?? ""
                let currentPhase = serverState.nextRequest(cookieHeader: cookieHeader)

                let url = request.url!
                switch currentPhase {
                case 0:
                    // First attempt returns unmatched log; 1.0s retry returns matched log (HTTP 200)
                    let emptyPayload = "{\"result\":{\"content\":{\"logs\":[]}}}"
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        Data(emptyPayload.utf8)
                    )
                case 1:
                    let matchedObj: [String: Any] = [
                        "result": [
                            "content": [
                                "logs": [
                                    [
                                        "sentAt": baseMs,
                                        "text": "배포 완료",
                                        "attachments": [["title": "릴리즈 #1", "text": "성공"]],
                                    ],
                                ],
                            ],
                        ],
                    ]
                    let data = try JSONSerialization.data(withJSONObject: matchedObj)
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        data
                    )
                case 2:
                    // 302 redirect blocked by NoRedirectTestDelegate -> invalidates cache and refreshes cookie from DB
                    if cookieHeader == "SESSION=secret-token-v1" {
                        withTempSQLiteDB(at: cookieDB) { db in
                            execSQLite(db, "UPDATE cookies SET value = 'secret-token-v2';")
                        }
                        return (
                            HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://login.example.invalid"])!,
                            Data()
                        )
                    }
                    let okObj: [String: Any] = [
                        "result": [
                            "content": [
                                "logs": [
                                    [
                                        "sentAt": baseMs,
                                        "text": "리다이렉트 복구",
                                        "attachments": [["title": "복구 첨부", "text": "토큰 v2"]],
                                    ],
                                ],
                            ],
                        ],
                    ]
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        try JSONSerialization.data(withJSONObject: okObj)
                    )
                case 3:
                    // 401 unauthorized invalidates cached cookie and returns nil when DB cookie unchanged
                    return (
                        HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        Data()
                    )
                default:
                    // 403 forbidden invalidates cached cookie as well
                    return (
                        HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        Data()
                    )
                }
            }

            // 1. HTTP 200 + 1.0s retry via FakeScheduler
            let notif1 = DoorayNotification(
                recId: 10,
                title: "Dooray! News",
                subtitle: nil,
                body: "배포 완료",
                cleanBody: "배포 완료",
                priority: .bot,
                deliveredDate: baseTime,
                isTest: false,
                channelId: "55501"
            )
            #expect(enricher.shouldEnrich(notif1))

            let retryResult: NotificationAttachment? = await withCheckedContinuation { cont in
                enricher.enrich(notification: notif1, channelId: "55501") { _, att in
                    cont.resume(returning: att)
                }
                // Wait until attempt 1 completes and schedules its 1.0s retry, then advance FakeScheduler.
                Task.detached {
                    for _ in 0..<200 {
                        if enricher.hasPendingRetryForTesting { break }
                        try? await Task.sleep(nanoseconds: 5_000_000)
                    }
                    scheduler.advance(by: 1.0)
                }
            }
            #expect(retryResult?.title == "릴리즈 #1")

            // 2. HTTP 302 invalidates cached v1 cookie and immediately retries with fresh v2 cookie
            serverState.setPhase(2)
            let notif2 = DoorayNotification(
                recId: 11,
                title: "GitHub Bot",
                subtitle: nil,
                body: "리다이렉트 복구",
                cleanBody: "리다이렉트 복구",
                priority: .bot,
                deliveredDate: baseTime,
                isTest: false,
                channelId: "55501"
            )
            let redirectRecovered: NotificationAttachment? = await withCheckedContinuation { cont in
                enricher.enrich(notification: notif2, channelId: "55501") { _, att in
                    cont.resume(returning: att)
                }
            }
            #expect(redirectRecovered?.title == "복구 첨부")
            let cookiesSnapshot = serverState.seenCookies()
            #expect(cookiesSnapshot.contains("SESSION=secret-token-v1"))
            #expect(cookiesSnapshot.contains("SESSION=secret-token-v2"))

            // 3. HTTP 401 and 403 invalidate cache; probeLatestAttachment returns nil
            serverState.setPhase(3)
            let probe401 = enricher.probeLatestAttachment(channelId: "55501")
            #expect(probe401 == nil)
            #expect(enricher.hasCachedCookieForTesting == false)

            serverState.setPhase(4)
            let probe403 = enricher.probeLatestAttachment(channelId: "55501")
            #expect(probe403 == nil)
            #expect(enricher.hasCachedCookieForTesting == false)

            // 4. Memory pressure purge clears cookie cache cleanly
            #expect(enricher.readSessionCookieForTesting(host: host) == "secret-token-v2")
            #expect(enricher.hasCachedCookieForTesting == true)
            enricher.purgeCachesOnMemoryPressure(critical: true)
            #expect(enricher.hasCachedCookieForTesting == false)

            // 5. Security invariant: SESSION token NEVER logged
            #expect(!logger.messages.contains { $0.contains("secret-token-v1") || $0.contains("secret-token-v2") })
        }
    }

    @Test("attemptedIds caps at 300 FIFO and critical memory pressure trims to 100")
    func attemptedIdsCapAndMemoryTrim() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'cap-token', 100, 100);")
            }

            let host = "mock-cap-\(UUID().uuidString.lowercased()).dooray.com"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let baseMs = clock.now().timeIntervalSince1970 * 1000.0
            let scheduler = FakeScheduler(clock: clock)

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config, delegate: NoRedirectTestDelegate(), delegateQueue: nil)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }

            StubURLProtocol.register(host: host) { request in
                let payload: [String: Any] = [
                    "result": [
                        "content": [
                            "logs": [
                                [
                                    "sentAt": baseMs,
                                    "text": "캡 테스트",
                                    "attachments": [["title": "캡 첨부", "text": "ok"]],
                                ],
                            ],
                        ],
                    ],
                ]
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: payload)
                )
            }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            for i in 1...305 {
                let notif = DoorayNotification(
                    recId: Int64(i),
                    title: "Dooray! News",
                    subtitle: nil,
                    body: "캡 테스트",
                    cleanBody: "캡 테스트",
                    priority: .bot,
                    deliveredDate: clock.now(),
                    isTest: false,
                    channelId: "55501"
                )
                let _: NotificationAttachment? = await withCheckedContinuation { cont in
                    enricher.enrich(notification: notif, channelId: "55501") { _, att in
                        cont.resume(returning: att)
                    }
                }
            }

            #expect(enricher.attemptedCountForTesting == 300)
            enricher.purgeCachesOnMemoryPressure(critical: true)
            #expect(enricher.attemptedCountForTesting == 100)
        }
    }

    @Test("Step 4 audit: retry completion fires with nil even if enricher deallocates before retry timer")
    func retryCompletionFiresOnDeinit() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'tok', 100, 100);")
            }

            let host = "mock-\(UUID().uuidString.lowercased()).dooray.com"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config, delegate: NoRedirectTestDelegate(), delegateQueue: nil)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }

            StubURLProtocol.register(host: host) { request in
                let payload = "{\"result\":{\"content\":{\"logs\":[]}}}"
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                    Data(payload.utf8)
                )
            }

            final class ResultBox: @unchecked Sendable {
                private let lock = NSLock()
                var called = false
                var att: NotificationAttachment?
                func record(_ a: NotificationAttachment?) {
                    lock.withLock {
                        called = true
                        att = a
                    }
                }
            }
            let result = ResultBox()

            do {
                let enricher = DoorayAttachmentEnricher(
                    cookieDBPath: cookieDB,
                    deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                    session: session,
                    clock: clock,
                    scheduler: scheduler,
                    callbackQueue: nil
                )
                let notif = DoorayNotification(
                    recId: 77,
                    title: "Dooray! News",
                    subtitle: nil,
                    body: "Comment",
                    cleanBody: "Comment",
                    priority: .bot,
                    deliveredDate: clock.now(),
                    isTest: false,
                    channelId: "55501"
                )
                enricher.enrich(notification: notif, channelId: "55501") { _, att in
                    result.record(att)
                }
                for _ in 0..<50 where scheduler.pendingCount == 0 {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                #expect(scheduler.pendingCount == 1)
            }

            // Enricher is now deallocated; advancing scheduler must still invoke completion(nil)
            scheduler.advance(by: 1.0)
            #expect(result.called)
            #expect(result.att == nil)
        }
    }

    @Test("shouldEnrich accepts standalone bot-sender body and extractAttachment fills preview text from secondary attachments")
    func standaloneBotEnrichAndSecondaryAttachmentPreview() {
        let enricher = DoorayAttachmentEnricher()
        let standaloneBot = NotificationClassifier.makeNotification(
            recId: 501,
            title: "운영 현황 (플랫폼실)",
            subtitle: nil,
            body: "Alert Monitor",
            deliveredDate: Date(timeIntervalSince1970: 1_800_000_000),
            isTest: false,
            channelId: "55501",
            rule: MentionRule()
        )
        #expect(standaloneBot.priority == .bot)
        #expect(enricher.shouldEnrich(standaloneBot))

        let multiLog: [String: Any] = [
            "attachments": [
                [
                    "title": "분석 요약 | 16:30 KST ~ 16:40 KST | 1건",
                    "color": "#4757C4",
                ],
                [
                    "title": "[긴급] 이슈 제목",
                    "text": "이슈 본문",
                ],
            ],
        ]
        let extracted = enricher.extractAttachment(from: multiLog)
        #expect(extracted?.title == "분석 요약 | 16:30 KST ~ 16:40 KST | 1건")
        #expect(extracted?.colorHex == "#4757C4")
        #expect(extracted?.extraCount == 1)
        #expect(extracted?.text == "[긴급] 이슈 제목\n이슈 본문")
    }

    @Test("Step 1: DoorayAttachmentEnricher coalesces concurrent channel requests and negative-caches cookie misses")
    func perChannelCoalescingAndNegativeCookieCache() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            let host = "coalesce-\(UUID().uuidString.lowercased()).example.dooray.com"
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.example.dooray.com', 'SESSION', 'tok-coalesce', 200, 100);")
            }

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let httpCalls = LockedBox(0)
            let nowMs = Int64(clock.now().timeIntervalSince1970 * 1000)

            StubURLProtocol.register(host: host) { request in
                httpCalls.withLock { $0 += 1 }
                let payload: [String: Any] = [
                    "result": [
                        "content": [
                            "logs": [
                                [
                                    "sentAt": nowMs,
                                    "text": "Msg 1",
                                    "attachments": [["title": "제목 1", "text": "본문 1"]],
                                ],
                                [
                                    "sentAt": nowMs + 100,
                                    "text": "Msg 2",
                                    "attachments": [["title": "제목 2", "text": "본문 2"]],
                                ],
                            ],
                        ],
                    ],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, data)
            }
            defer { StubURLProtocol.unregister(host: host) }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            let n1 = DoorayNotification(recId: 1, title: "Dooray! News", subtitle: nil, body: "Msg 1", cleanBody: "Msg 1", priority: .bot, deliveredDate: clock.now(), isTest: false, channelId: "7701")
            let n2 = DoorayNotification(recId: 2, title: "Dooray! News", subtitle: nil, body: "Msg 2", cleanBody: "Msg 2", priority: .bot, deliveredDate: clock.now().addingTimeInterval(0.1), isTest: false, channelId: "7701")

            let results = LockedArray<(UUID, String?)>()
            enricher.enrich(notification: n1, channelId: "7701") { id, att in results.append((id, att?.title)) }
            enricher.enrich(notification: n2, channelId: "7701") { id, att in results.append((id, att?.title)) }

            for _ in 0..<80 where results.count < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(results.count == 2)
            #expect(httpCalls.value == 1)

            // Negative cookie cache: missing cookie DB skips repeated SQLite probes cleanly
            let missingEnricher = DoorayAttachmentEnricher(
                cookieDBPath: dir.appendingPathComponent("MissingCookies").path,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            #expect(missingEnricher.readSessionCookieForTesting(host: host) == nil)
            #expect(missingEnricher.readSessionCookieForTesting(host: host) == nil)

            // Cache miss within 2.5s TTL still fetches fresh WAPI logs & matches log["bot"]["name"]
            let delayedHost = "cache-miss-\(UUID().uuidString.lowercased()).example.dooray.com"
            let delayedCalls = LockedBox(0)
            StubURLProtocol.register(host: delayedHost) { request in
                let callIdx = delayedCalls.withLock {
                    $0 += 1
                    return $0
                }
                let logsPayload: [[String: Any]]
                if callIdx == 1 {
                    logsPayload = [
                        [
                            "sentAt": nowMs,
                            "text": "첫 메시지",
                            "attachments": [["title": "첫 첨부", "text": "내용"]],
                        ],
                    ]
                } else {
                    logsPayload = [
                        [
                            "sentAt": nowMs - 25_000,
                            "text": "",
                            "bot": ["name": "Daily-리포트"],
                            "attachments": [["title": "데일리 요약", "text": "처리 3건"]],
                        ],
                    ]
                }
                let payload: [String: Any] = ["result": ["content": ["logs": logsPayload]]]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, data)
            }
            defer { StubURLProtocol.unregister(host: delayedHost) }

            let delayedEnricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: delayedHost),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let d1 = DoorayNotification(recId: 10, title: "AI 업무 공유", subtitle: nil, body: "첫 메시지", cleanBody: "첫 메시지", priority: .bot, deliveredDate: clock.now(), isTest: false, channelId: "7702")
            let d2 = DoorayNotification(recId: 11, title: "AI 업무 공유", subtitle: nil, body: "Daily-리포트", cleanBody: "Daily-리포트", priority: .bot, deliveredDate: clock.now().addingTimeInterval(0.2), isTest: false, channelId: "7702")

            let delayedBox1 = LockedBox<NotificationAttachment?>(nil)
            let done1 = LockedBox(false)
            delayedEnricher.enrich(notification: d1, channelId: "7702") { _, att in
                delayedBox1.withLock { $0 = att }
                done1.withLock { $0 = true }
            }
            for _ in 0..<80 where !done1.value {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(delayedBox1.value?.title == "첫 첨부")

            clock.advance(by: 0.2)
            let delayedBox2 = LockedBox<NotificationAttachment?>(nil)
            let done2 = LockedBox(false)
            delayedEnricher.enrich(notification: d2, channelId: "7702") { _, att in
                delayedBox2.withLock { $0 = att }
                done2.withLock { $0 = true }
            }
            for _ in 0..<80 where !done2.value {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(delayedBox2.value?.title == "데일리 요약")
            #expect(delayedCalls.value == 2)

            // Concurrent duplicate enrich calls for same notification ID must deliver to BOTH callers once,
            // and cookie DB update within 60s TTL must invalidate cached cookie immediately.
            let dupHost = "dup-\(UUID().uuidString.lowercased()).example.dooray.com"
            let dupFetchCount = LockedBox(0)
            let observedDupCookies = LockedArray<String>()
            StubURLProtocol.register(host: dupHost) { request in
                dupFetchCount.withLock { $0 += 1 }
                if let cookie = request.value(forHTTPHeaderField: "Cookie") {
                    observedDupCookies.append(cookie)
                }
                Thread.sleep(forTimeInterval: 0.05)
                let payload: [String: Any] = [
                    "result": [
                        "content": [
                            "logs": [
                                [
                                    "sentAt": nowMs,
                                    "text": "중복 요청 테스트",
                                    "attachments": [["title": "동시 첨부", "text": "정상 전달"]],
                                ],
                            ],
                        ],
                    ],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, data)
            }
            defer { StubURLProtocol.unregister(host: dupHost) }

            let dupEnricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: dupHost),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let dupNotif = DoorayNotification(
                recId: 77,
                title: "Dooray! News",
                subtitle: nil,
                body: "중복 요청 테스트",
                cleanBody: "중복 요청 테스트",
                priority: .bot,
                deliveredDate: clock.now(),
                isTest: false,
                channelId: "7799"
            )
            let cb1Calls = LockedBox(0)
            let cb2Calls = LockedBox(0)
            let cb1Title = LockedBox<String?>(nil)
            let cb2Title = LockedBox<String?>(nil)
            dupEnricher.enrich(notification: dupNotif, channelId: "7799") { _, att in
                cb1Calls.withLock { $0 += 1 }
                cb1Title.withLock { $0 = att?.title }
            }
            dupEnricher.enrich(notification: dupNotif, channelId: "7799") { _, att in
                cb2Calls.withLock { $0 += 1 }
                cb2Title.withLock { $0 = att?.title }
            }
            for _ in 0..<80 where cb1Calls.value == 0 || cb2Calls.value == 0 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 30_000_000)
            #expect(cb1Calls.value == 1)
            #expect(cb2Calls.value == 1)
            #expect(cb1Title.value == "동시 첨부")
            #expect(cb2Title.value == "동시 첨부")
            #expect(dupFetchCount.value == 1)

            // Updating Cookies DB within 60s TTL must immediately reflect the new SESSION value
            _ = dupEnricher.readSessionCookieForTesting(host: dupHost)
            clock.advance(by: 5.0)
            try FileManager.default.removeItem(atPath: cookieDB)
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'secret-token-v2', 200, 200);")
            }
            #expect(dupEnricher.readSessionCookieForTesting(host: dupHost) == "secret-token-v2")
        }
    }

    @Test("Milestone 8: case-insensitive matchAttachment and purgeGeneration drops stale cache write")
    func caseInsensitiveMatchAndPurgeGeneration() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'gen-token', 100, 100);")
            }
            let baseTime = Date(timeIntervalSince1970: 1_796_270_000)
            let clock = FakeClock(initialDate: baseTime)
            let host = "purgegen.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: FakeScheduler(clock: clock),
                callbackQueue: nil
            )

            // Case-insensitive match
            let logsCase: [[String: Any]] = [[
                "sentAt": baseTime.timeIntervalSince1970 * 1000.0,
                "text": "Deployment FAILED on PROD-API",
                "attachments": [["title": "Alert Title", "text": "Service down"]],
            ]]
            let ciNotif = DoorayNotification(
                recId: 99, title: "Ops", subtitle: nil, body: "deployment failed on prod-api",
                cleanBody: "deployment failed on prod-api", priority: .bot, deliveredDate: baseTime, isTest: false
            )
            #expect(enricher.matchAttachment(in: logsCase, for: ciNotif)?.title == "Alert Title")

            // Stale fetch after purgeCachesOnMemoryPressure must NOT repopulate channelLogsCache
            let fetchCount = LockedBox(0)
            let sem = DispatchSemaphore(value: 0)
            let payload = """
            {"result":{"content":{"hasPrev":false,"logs":[{"id":"1","channelId":"8801","seq":1,"type":0,"sentAt":\(Int64(baseTime.timeIntervalSince1970 * 1000)),"text":"테스트 본문","attachments":[{"title":"구버전 첨부","text":"본문"}]}]}}}
            """
            StubURLProtocol.register(host: host) { request in
                let count = fetchCount.withLock { $0 += 1; return $0 }
                if count == 1 {
                    sem.wait()
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(payload.utf8))
            }
            defer { StubURLProtocol.unregister(host: host) }

            let req1Done = LockedBox(false)
            enricher.fetchRecentChannelLogs(channelId: "8801", limit: 5, bypassLogCache: false) { _ in
                req1Done.withLock { $0 = true }
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            enricher.purgeCachesOnMemoryPressure(critical: false)
            sem.signal()
            for _ in 0..<60 where !req1Done.value {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 20_000_000)

            let req2Done = LockedBox(false)
            enricher.fetchRecentChannelLogs(channelId: "8801", limit: 5, bypassLogCache: false) { _ in
                req2Done.withLock { $0 = true }
            }
            for _ in 0..<60 where !req2Done.value {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(fetchCount.value == 2)
        }
    }

    @Test("fetchThreadChannels parses feed/references/files and resolveMemberNames batches, caches, and coalesces")
    func threadChannelsAndMemberResolutionWAPI() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'thread-token', 100, 100);")
            }

            let baseTime = Date(timeIntervalSince1970: 1_796_280_000)
            let clock = FakeClock(initialDate: baseTime)
            let host = "threadapi.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: FakeScheduler(clock: clock),
                callbackQueue: nil
            )

            let requestsSeen = LockedArray<String>()
            let t1Ms = Int64(baseTime.addingTimeInterval(-60).timeIntervalSince1970 * 1000)
            let t2Ms = Int64(baseTime.timeIntervalSince1970 * 1000)
            let threadPayload = """
            {
              "result": {
                "contents": [
                  {
                    "channelId": "7001001",
                    "parentChannelId": "5001001",
                    "parentChannelLogId": "8001001",
                    "threadLogs": ["8001002", "8001003"],
                    "title": "",
                    "seq": 5,
                    "readSeq": 3,
                    "unreadCount": 2,
                    "updatedAt": \(t2Ms)
                  },
                  {
                    "channelId": "7001002",
                    "parentChannelId": "5001002",
                    "parentChannelLogId": "8002001",
                    "threadLogs": ["8002002"],
                    "title": "",
                    "seq": 2,
                    "readSeq": 2,
                    "unreadCount": 0,
                    "updatedAt": \(t1Ms)
                  }
                ],
                "references": {
                  "channelMap": {
                    "5001001": {"channelId": "5001001", "title": "[팀] 서비스 배포", "type": "private"},
                    "5001002": {"channelId": "5001002", "title": "", "opponentId": "9002", "type": "direct"}
                  },
                  "channelLogMap": {
                    "8001001": {"id": "8001001", "channelId": "5001001", "seq": 10, "type": 0, "senderId": "9001", "sentAt": \(t1Ms), "text": "repo 서버에 잠깐 올려서 넘기기"},
                    "8001002": {"id": "8001002", "channelId": "7001001", "seq": 4, "type": 0, "senderId": "9002", "sentAt": \(t2Ms - 5000), "text": "굿"},
                    "8001003": {"id": "8001003", "channelId": "7001001", "seq": 5, "type": 0, "senderId": "9003", "sentAt": \(t2Ms), "text": "", "file": {"fileName": "deploy.png", "mimeType": "image/png"}},
                    "8002001": {"id": "8002001", "channelId": "5001002", "seq": 4, "type": 0, "senderId": "9002", "sentAt": \(t1Ms), "text": "DM 스레드 원글"},
                    "8002002": {"id": "8002002", "channelId": "7001002", "seq": 2, "type": 0, "senderId": "9002", "sentAt": \(t1Ms), "text": "", "file": {"fileName": "report.pdf", "mimeType": "application/pdf"}}
                  }
                }
              }
            }
            """
            let memberPayload = """
            {
              "result": {
                "contents": [
                  {"id": "9001", "name": "김개발"},
                  {"id": "9002", "name": "박리드"},
                  {"id": "9003", "name": "이디자인"}
                ]
              }
            }
            """

            StubURLProtocol.register(host: host) { request in
                let pathAndQuery = (request.url?.path ?? "") + (request.url?.query.map { "?\($0)" } ?? "")
                requestsSeen.append(pathAndQuery)
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                if pathAndQuery.hasPrefix("/messenger/v1/api/thread-channels") {
                    return (resp, Data(threadPayload.utf8))
                } else {
                    return (resp, Data(memberPayload.utf8))
                }
            }
            defer { StubURLProtocol.unregister(host: host) }

            let snap1 = LockedBox<DoorayThreadChannelsSnapshot?>(nil)
            let snap2 = LockedBox<DoorayThreadChannelsSnapshot?>(nil)
            enricher.fetchThreadChannels { snap in snap1.withLock { $0 = snap } }
            enricher.fetchThreadChannels { snap in snap2.withLock { $0 = snap } }

            for _ in 0..<80 where snap1.value == nil || snap2.value == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let snapshot = try #require(snap1.value)
            #expect(snap2.value == snapshot)
            #expect(snapshot.threads.count == 2)
            #expect(snapshot.threads[0].channelId == "7001001")
            #expect(snapshot.threads[0].parentChannelTitle == "[팀] 서비스 배포")
            #expect(snapshot.threads[0].rootMessageText == "repo 서버에 잠깐 올려서 넘기기")
            #expect(snapshot.threads[0].recentEntries.count == 2)
            #expect(snapshot.threads[0].recentEntries[0].displayText == "굿")
            #expect(snapshot.threads[0].recentEntries[1].displayText == "[사진] deploy.png")
            #expect(snapshot.threads[1].parentChannelOpponentId == "9002")
            #expect(snapshot.threads[1].recentEntries[0].displayText == "[파일] report.pdf")
            #expect(requestsSeen.elements.filter { $0 == "/messenger/v1/api/thread-channels" }.count == 1)

            // Batch resolveMemberNames (invalid non-digit IDs filtered out, valid IDs cached on reuse)
            let names1 = LockedBox<[String: String]?>(nil)
            enricher.resolveMemberNames(memberIds: ["9003", "bad-id", "9001", "9002"]) { map in
                names1.withLock { $0 = map }
            }
            for _ in 0..<80 where names1.value == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(names1.value == ["9001": "김개발", "9002": "박리드", "9003": "이디자인"])
            let memberRequestsBeforeCache = requestsSeen.elements.filter { $0.hasPrefix("/v2/wapi/members") }.count
            #expect(memberRequestsBeforeCache == 1)
            #expect(requestsSeen.elements.contains("/v2/wapi/members?ids=9001,9002,9003"))

            let names2 = LockedBox<[String: String]?>(nil)
            enricher.resolveMemberNames(memberIds: ["9002", "9003"]) { map in
                names2.withLock { $0 = map }
            }
            for _ in 0..<40 where names2.value == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(names2.value == ["9002": "박리드", "9003": "이디자인"])
            #expect(requestsSeen.elements.filter { $0.hasPrefix("/v2/wapi/members") }.count == 1)

            // Purge critical clears memberNameCache
            enricher.purgeCachesOnMemoryPressure(critical: true)
            let names3 = LockedBox<[String: String]?>(nil)
            enricher.resolveMemberNames(memberIds: ["9001"]) { map in
                names3.withLock { $0 = map }
            }
            for _ in 0..<80 where names3.value == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(names3.value == ["9001": "김개발"])
            #expect(requestsSeen.elements.filter { $0.hasPrefix("/v2/wapi/members") }.count == 2)
        }
    }
}
