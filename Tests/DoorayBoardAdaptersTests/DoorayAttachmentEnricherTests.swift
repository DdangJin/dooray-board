@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import ImageIO
import Testing

// Gated responses block URLProtocol loading; don't stack independent gates on the same loader.
@Suite("DoorayAttachmentEnricher Parity & Offline HTTP", .serialized)
struct DoorayAttachmentEnricherTests {
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC")!
    private static let gif = Data(base64Encoded: "R0lGODlhDAAMAPAAAP8A/wAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQADAAAACwAAAAADAAMAAACCoSPqcvtD6OclBUAIfkEAAwAAAAsAAAAAAwADACAAIAAAAAAAgqEj6nL7Q+jnJQVADs=")!

    /// A photo message as the server reports it, before its picture is loaded.
    private static func photo(_ seq: Int64 = 1, in channel: String, at date: Date) -> DoorayNotification {
        DoorayNotification(title: "테스트", subtitle: nil, body: "[사진] photo-\(seq).png", deliveredDate: date,
                           isTest: false, channelId: channel, channelSeq: seq, mediaKind: .photo)
    }

    private static func photoRow(_ seq: Int64 = 1, in channel: String, file: String = "81") -> [String: Any] {
        ["id": "7\(seq)", "seq": seq, "channelId": channel, "type": 4, "sentAt": 1_800_000_000_000 + seq,
         "file": ["id": file, "fileName": "photo-\(seq).png", "mimeType": "image/png"]]
    }

    private static func logsPage(_ rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["result": ["content": ["hasPrev": false, "logs": rows]]])
    }

    @Test("Only empty or filename-only upload text is replaced with a typed attachment label")
    func filenameOnlyDisplay() {
        func entry(_ text: String, file: String?, image: Bool) -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(id: "1", channelId: "12", seq: 1, type: 4, senderId: "3", senderName: nil,
                                  sentAt: Date(timeIntervalSince1970: 1_800_000_000), text: text, isBotMessage: false,
                                  attachment: nil, fileName: file, isImageFile: image)
        }
        #expect(entry("chart.png", file: "chart.png", image: true).displayText == "[사진] chart.png")
        #expect(entry("report.csv", file: "report.csv", image: false).displayText == "[파일] report.csv")
        #expect(entry("", file: "chart.png", image: true).displayText == "[사진] chart.png")
        #expect(entry("chart.png 설명", file: "chart.png", image: true).displayText == "chart.png 설명")
        #expect(entry("자료 확인", file: "report.csv", image: false).displayText == "자료 확인")
        #expect(entry("chart.png", file: nil, image: false).displayText == "chart.png")
    }

    @Test("Photo bursts reject excess work without blocking and release capacity after completion")
    func previewAdmission() throws {
        let queue = DispatchQueue(label: "preview-test")
        let worker = MediaPreview(queue: queue)
        let small = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC"))
        let results = LockedArray<Bool>()
        func submit(_ data: Data) {
            worker.prepare(data) { results.append($0 != nil) }
        }
        queue.suspend()
        submit(Data(count: 16 * 1024 * 1024 + 1))
        #expect(results.elements == [false])
        for _ in 0..<9 { submit(small) }
        #expect(results.elements == [false, false])
        queue.resume()
        queue.sync {}
        #expect(results.elements == [false, false] + Array(repeating: true, count: 8))

        results.removeAll()
        queue.suspend()
        let large = Data(count: 16 * 1024 * 1024)
        submit(large)
        submit(large)
        submit(small)
        #expect(results.elements == [false])
        queue.resume()
        queue.sync {}
        submit(small)
        queue.sync {}
        #expect(results.elements == [false, false, false, true])
    }

    @Test("Static previews preserve orientation, transparency and small originals off the main thread")
    @MainActor
    func boundedStaticPreviews() async throws {
        for (width, height, orientation, expectedWidth, expectedHeight) in [
            (1600, 800, 1, 560, 280), (800, 1600, 1, 140, 280), (2048, 256, 1, 1024, 128),
            (1600, 800, 6, 140, 280), (80, 40, 1, 80, 40),
        ] {
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let data = NSMutableData()
            let type = orientation == 1 ? "public.png" : "public.jpeg"
            let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
            let image = try #require(context.makeImage())
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            try #require(CGImageDestinationFinalize(destination))
            let original = data as Data
            let (preview, wasMain): (Data?, Bool) = await withCheckedContinuation { continuation in
                MediaPreview().prepare(original) { continuation.resume(returning: ($0, Thread.isMainThread)) }
            }
            #expect(!wasMain)
            let bytes = try #require(preview)
            let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
            let output = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(output.width == expectedWidth)
            #expect(output.height == expectedHeight)
            if orientation == 1 { #expect(output.alphaInfo != .none && output.alphaInfo != .noneSkipLast && output.alphaInfo != .noneSkipFirst) }
            if width == 80 { #expect(bytes == original) }
        }
    }

    @Test("Image validation checks the dimensions of later TIFF pages")
    func multipageTIFFPreview() throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 2, nil))
        for (width, height) in [(3, 5), (7, 11)] {
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let page = try #require(context.makeImage())
            CGImageDestinationAddImage(destination, page, nil)
        }
        try #require(CGImageDestinationFinalize(destination))
        let original = data as Data
        #expect(MediaPreview.validatedImage(original, maxPixelCount: 15) == nil)
        #expect(MediaPreview.validatedImage(original, maxPixelCount: 77) == original)
    }

    @Test("A nearby photo cannot replace the referenced photo, and a message without a sequence gets no preview")
    func consecutivePhotoPreviews() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let logs = [Self.photoRow(1, in: "12", file: "81"), Self.photoRow(2, in: "12", file: "82")]
        var item = Self.photo(1, in: "12", at: now)
        #expect(MediaPreview.path(in: logs, for: item, channelId: "12") == "/messenger/v2/api/channel/12/file/81")
        #expect(MediaPreview.path(in: logs.reversed(), for: item, channelId: "12") == "/messenger/v2/api/channel/12/file/81")
        item.channelSeq = 2
        #expect(MediaPreview.path(in: logs, for: item, channelId: "12") == "/messenger/v2/api/channel/12/file/82")
        item.channelSeq = 3
        #expect(MediaPreview.path(in: logs, for: item, channelId: "12") == nil)
        item.channelSeq = nil
        #expect(MediaPreview.path(in: logs, for: item, channelId: "12") == nil)
    }

    private struct ImmediateEnrichmentRetry: SchedulerPort {
        let scheduler: FakeScheduler

        func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            let token = scheduler.scheduleOnce(after: delay, action: action)
            if delay == 1 { scheduler.advance(by: delay) }
            return token
        }

        func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            scheduler.scheduleRepeating(interval: interval, action: action)
        }
    }

    private enum PhotoPageCase: CaseIterable {
        case bothListed, newRowOnRetry
    }

    @Test("Coalesced photo deliveries each get their own picture, and retry for a row that was not yet listed",
          arguments: PhotoPageCase.allCases)
    private func coalescedPhotoDeliveries(scenario: PhotoPageCase) async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'fixture', 100, 100);")
            }
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: date)
            let host = "photo-page-\(UUID().uuidString.lowercased()).dooray.com"
            let rows = [Self.photoRow(1, in: "12", file: "81"), Self.photoRow(2, in: "12", file: "82")]
            let initial = try Self.logsPage(scenario == .bothListed ? rows : [rows[0]])
            let retry = try Self.logsPage([rows[1]])
            let firstRequestGate = DispatchSemaphore(value: 0)
            let logRequests = LockedBox(0)
            let fileRequests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let data: Data
                switch url.lastPathComponent {
                case "logs":
                    let firstRequest = logRequests.withLock { $0 += 1; return $0 == 1 }
                    if firstRequest && firstRequestGate.wait(timeout: .now() + 30) == .timedOut {
                        throw URLError(.timedOut)
                    }
                    data = firstRequest ? initial : retry
                case "81", "82":
                    fileRequests.append(url.lastPathComponent)
                    data = url.lastPathComponent == "81" ? Self.png : Self.gif
                default: throw URLError(.resourceUnavailable)
                }
                let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (response, data)
            }
            defer { StubURLProtocol.unregister(host: host) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: ImmediateEnrichmentRetry(scheduler: FakeScheduler(clock: clock)), callbackQueue: nil
            )
            let items = [Self.photo(1, in: "12", at: date), Self.photo(2, in: "12", at: date.addingTimeInterval(1))]
            let previews: [Data?] = await withCheckedContinuation { continuation in
                let results = LockedBox([(Int, Data?)]())
                for (index, item) in items.enumerated() {
                    enricher.enrich(notification: item, channelId: "12") { _, attachment in
                        let previews = results.withLock { values -> [Data?]? in
                            values.append((index, attachment?.previewData))
                            return values.count == 2 ? values.sorted { $0.0 < $1.0 }.map(\.1) : nil
                        }
                        if let previews { continuation.resume(returning: previews) }
                    }
                }
                // Both deliveries join the existing request before releasing its response.
                _ = enricher.attemptedCountForTesting
                firstRequestGate.signal()
            }
            #expect(previews == [Self.png, Self.gif])
            #expect(logRequests.value == (scenario == .bothListed ? 1 : 2))
            #expect(fileRequests.elements.sorted() == ["81", "82"])
        }
    }

    @Test("Only the message's own row in the right channel can supply a preview")
    func mediaRoutes() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let ms = date.timeIntervalSince1970 * 1000
        let sticker: [String: Any] = [
            "seq": 2, "type": 5, "sentAt": ms, "channelId": "12",
            "text": #"{"prefixUrl":"https://example.invalid/","stickerPackId":16,"stickerId":"01"}"#,
        ]
        let photo: [String: Any] = [
            "seq": 1, "type": 4, "sentAt": ms - 500, "file": ["id": "34", "mimeType": "image/png"],
        ]
        func path(_ logs: [[String: Any]], _ mediaKind: MediaKind?, seq: Int64) -> String? {
            let item = DoorayNotification(title: "테스트", subtitle: nil, body: "[스티커]", deliveredDate: date,
                                          isTest: false, channelId: "12", channelSeq: seq, mediaKind: mediaKind)
            return MediaPreview.path(in: logs, for: item, channelId: "12")
        }
        #expect(path([photo, sticker], .sticker, seq: 2) == "/messenger/v1/api/stickers/16/01?size=large")
        let quotedSticker = sticker.merging([
            "type": 10, "text": #"{"type":5,"text":"{\"stickerPackId\":16,\"stickerId\":\"01\"}"}"#,
        ]) { $1 }
        #expect(path([quotedSticker], .sticker, seq: 2) == "/messenger/v1/api/stickers/16/01?size=large")
        let photoPath = "/messenger/v2/api/channel/12/file/34"
        #expect(path([sticker, photo], .photo, seq: 1) == photoPath)
        #expect(path([sticker], nil, seq: 2) == nil)
        #expect(path([photo, sticker], .sticker, seq: 1) == nil)
        #expect(path([photo, sticker], .photo, seq: 2) == nil)
        let explicitPhoto = photo.merging(["channelId": "12"]) { $1 }
        #expect(path([explicitPhoto], .photo, seq: 1) == photoPath)
        for wrongRoom: Any in ["99", NSNull(), 12] {
            let impostor = photo.merging([
                "channelId": wrongRoom, "file": ["id": "35", "mimeType": "image/png"],
            ]) { $1 }
            #expect(path([impostor], .photo, seq: 1) == nil)
            #expect(path([impostor, photo], .photo, seq: 1) == photoPath)
            #expect(path([explicitPhoto, impostor], .photo, seq: 1) == photoPath)
        }
        for change: [String: Any] in [
            ["channelId": "99"], ["channelId": NSNull()], ["channelId": 12], ["seq": 3], ["type": 1],
            ["text": #"{"stickerPackId":16,"stickerId":"../01"}"#],
        ] {
            #expect(path([sticker.merging(change) { $1 }], .sticker, seq: 2) == nil)
        }
        #expect(MediaPreview.validatedImage(Data("not an image".utf8)) == nil)
        #expect(MediaPreview.validatedImage(Self.gif) == Self.gif)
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

    @Test("Captionless server attachments display the filename unchanged",
          arguments: ["도면.png", "도\t면.png", "도면.png\u{00A0}"])
    func serverPhotoFilenameFidelity(name: String) async throws {
        let photo = ["id": "81", "fileName": name, "mimeType": "image/png"]
        let reply = try await serverReply(wireText: name, file: photo)
        #expect(reply.cleanBody == "[사진] \(name)" && reply.mediaKind == .photo)
    }

    @Test("The row type decides whether text is a payload or the message itself", arguments: [
        (10, #"{"type":0,"text":"감사합니다."}"#, nil, "감사합니다."),
        (10, #"{"type":4,"text":"도면.png"}"#, "도면.png", "[사진] 도면.png"),
        (10, #"{"type":4,"text":"확인 부탁드립니다."}"#, "도면.png", "확인 부탁드립니다."),
        (10, #"{"type":5,"text":"{\"stickerPackId\":16,\"stickerId\":\"01\"}"}"#, nil, "[스티커]"),
        (10, #"{"type":77,"text":"private-example"}"#, nil, "지원하지 않는 형식의 메시지"),
        (9, #"{"channelTitle":"예시","log":{"type":0,"text":"전달한 글"}}"#, nil, "전달한 글"),
        (9, #"{"channelTitle":"예시","log":{"type":5,"text":"{\"stickerPackId\":16,\"stickerId\":\"01\"}"}}"#, nil, "[스티커]"),
        (9, #"{"channelTitle":"예시","log":{"type":4,"text":"표.csv","file":{"fileName":"표.csv","mimeType":"text/csv"}}}"#, nil, "[파일] 표.csv"),
        (9, #"{"channelTitle":"예시","log":{"type":10,"text":"{\"type\":0,\"text\":\"전달한 답장\"}"}}"#, nil, "전달한 답장"),
        (9, #"{"channelTitle":"예시"}"#, nil, "지원하지 않는 형식의 메시지"),
        (0, #"{"type":0,"text":"직접 쓴 JSON"}"#, nil, #"{"type":0,"text":"직접 쓴 JSON"}"#),
    ] as [(Int, String, String?, String)])
    func rowTypeSelectsBody(type: Int, wireText: String, photo: String?, expected: String) async throws {
        let file = photo.map { ["id": "81", "fileName": $0, "mimeType": "image/png"] }
        let reply = try await serverReply(wireText: wireText, file: file, type: type)
        #expect(reply.cleanBody == expected)
        #expect(reply.body == wireText)
        let mediaKind: MediaKind? = photo != nil ? .photo : (expected == "[스티커]" ? .sticker : nil)
        #expect(reply.mediaKind == mediaKind)
    }

    @Test("A forwarded message names the room and author it came from", arguments: [
        (#"{"channelTitle":"[예시] 장애 알림","log":{"type":0,"senderId":"77","customName":"Incoming","text":"[CRITICAL] host-1"}}"#,
         "FW: [예시] 장애 알림 · Incoming 작성\n[CRITICAL] host-1"),
        (#"{"channelTitle":"예시","log":{"type":0,"text":"전달한 글"}}"#, "FW: 예시\n전달한 글"),
        (#"{"channelTitle":" ","log":{"type":0,"customName":"Incoming","text":"전달한 글"}}"#, "FW: Incoming 작성\n전달한 글"),
        (#"{"log":{"type":0,"text":"전달한 글"}}"#, "FW: 전달한 메시지\n전달한 글"),
        (#"{"channelTitle":"예시","log":{"type":10,"customName":"Incoming","text":"{\"type\":0,\"text\":\"전달한 답장\"}"}}"#,
         "FW: 예시 · Incoming 작성\n전달한 답장"),
    ])
    func forwardedMessageNamesItsOrigin(wireText: String, expected: String) async throws {
        let forward = try await serverReply(wireText: wireText, type: 9)
        #expect(forward.annotatedBody == expected)
        #expect(forward.sender == "발신 예시")
        #expect(!forward.cleanBody.contains("FW:"))
    }

    @Test("Only a reply can mention the viewer directly; a forwarded mention was addressed elsewhere")
    func forwardedMentionIsNotDirect() async throws {
        let mention = #"[@나](dooray://1/members/9000 \"member\") 확인"#
        let reply = try await serverReply(wireText: #"{"type":0,"text":"\#(mention)"}"#, type: 10)
        #expect(reply.hasDirectMemberMention && reply.cleanBody == "@나 확인")
        let forward = try await serverReply(wireText: #"{"channelTitle":"예시","log":{"type":0,"text":"\#(mention)"}}"#, type: 9)
        #expect(!forward.hasDirectMemberMention && forward.cleanBody == "@나 확인")
    }

    private func serverReply(
        wireText: String, file: [String: String]? = nil, type: Int? = nil
    ) async throws -> DoorayNotification {
        var reply: DoorayNotification?
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.example.dooray.com', 'SESSION', 'fixture-only', 100, 100);")
            }
            let host = "fidelity-\(UUID().uuidString.lowercased()).example.dooray.com"
            let channelId = "7101"
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let ms = Int64(now.timeIntervalSince1970 * 1000)
            var log: [String: Any] = [
                "id": "71", "seq": 1, "channelId": channelId, "sentAt": ms,
                "text": wireText, "type": type ?? (file == nil ? 0 : 4), "senderName": "발신 예시",
            ]
            if let file { log["file"] = file }
            let payload = try JSONSerialization.data(withJSONObject: ["result": [
                "content": [
                    "type": "thread", "channelId": channelId, "parentChannelId": "7100",
                    "memberId": "9000", "members": ["9000"], "title": "테스트",
                    "seq": 1, "readSeq": 0, "unreadCount": 1, "updatedAt": ms,
                ],
                "references": [
                    "channelMap": ["7100": ["title": "테스트 대화방"]],
                    "channelLogMap": ["71": log],
                ],
            ]])
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let isDetail = url.path == "/messenger/v1/api/channel/\(channelId)"
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: isDetail ? 200 : 404, httpVersion: nil, headerFields: nil
                ))
                return (response, isDetail ? payload : Data())
            }
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: enricher, settingsStore: InMemorySettingsStore(), memberIdProvider: { "9000" },
                clock: clock, monotonicClock: clock, calendar: SystemCalendar(),
                scheduler: scheduler, callbackQueue: nil
            )
            watcher.start()
            defer { watcher.stop() }
            watcher.seedThreadCandidates([channelId])
            let deadline = Date().addingTimeInterval(30)
            while watcher.recentNotifications.isEmpty && Date() < deadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            reply = watcher.recentNotifications.first { $0.channelSeq == 1 }
        }
        return try #require(reply)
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

    @Test("WAPI failures log request IDs, not private errors or response contents")
    func wapiFailureLogging() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'private-session', 100, 100);")
            }
            let host = "mock-logging-\(UUID().uuidString.lowercased()).dooray.com"
            let logger = StubLogger()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }

            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                switch url.path {
                case "/messenger/v1/api/channel/701":
                    throw NSError(
                        domain: NSURLErrorDomain,
                        code: NSURLErrorCannotConnectToHost,
                        userInfo: [NSLocalizedDescriptionKey: "private name and URL: \(url.absoluteString)"]
                    )
                case "/messenger/v1/api/channel/702":
                    return (
                        try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)),
                        Data(#"{"result":{"content":{"channelId":"999999999","type":"thread","parentChannelId":"700","title":"private title","memberId":"888888888"}}}"#.utf8)
                    )
                default:
                    return (
                        try #require(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)),
                        Data("private body".utf8)
                    )
                }
            }

            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: FakeScheduler(clock: clock),
                logger: logger,
                callbackQueue: nil
            )
            let threads: DoorayThreadChannelsSnapshot? = await withCheckedContinuation { continuation in
                enricher.fetchThreadChannels(channelIds: ["701", "702"]) { continuation.resume(returning: $0) }
            }
            #expect(threads == nil)

            let logs: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: "703") { continuation.resume(returning: $0) }
            }
            #expect(logs == nil)
            #expect(logger.messages.sorted() == [
                "[enrich] level=warning event=wapiRequestFailed channelId=703 operation=channelLogs reason=httpStatus statusCode=503",
                "[enrich] level=warning event=wapiRequestFailed errorCode=\(NSURLErrorCannotConnectToHost) operation=threadDetail reason=transport threadId=701",
                "[enrich] level=warning event=wapiRequestFailed operation=threadDetail reason=invalidResponse threadId=702",
            ])
        }
    }

    @Test("A page fetched after an edit and a deletion still shows what was delivered", .timeLimit(.minutes(1)))
    func pageFetchedAfterChanges() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "originals-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 1, 1);")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            StubURLProtocol.register(host: host) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"""
                {"header":{"isSuccessful":true},"result":{"content":{"hasPrev":false,"logs":[
                  {"id":"m5","channelId":"201","seq":5,"flags":2,"type":0,"senderId":"901","sentAt":1796173205000,"text":"회의는 4시입니다"}
                ]}}}
                """#.utf8))
            }
            defer { StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            func original(_ seq: Int64, _ text: String) -> [String: Any] {
                ["id": "m\(seq)", "channelId": "201", "seq": seq, "text": text, "type": 0, "flags": 0,
                 "senderId": "901", "sentAt": 1_796_173_200_000 + seq * 1_000]
            }
            enricher.recentOriginals.record(original(5, "회의는 3시입니다"), channelId: "201", seq: 5)
            enricher.recentOriginals.record(original(6, "지운 말"), channelId: "201", seq: 6)
            enricher.recentOriginals.markDeleted(channelId: "201", seq: 6)
            let page: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: "201") { continuation.resume(returning: $0) }
            }
            #expect(page?.entries.map(\.text) == ["회의는 3시입니다", "지운 말"])
        }
    }

    @Test("Offline HTTP 200, 302 redirect cache invalidation, 401/403 cache invalidation, and 1.0s retry via StubURLProtocol", .timeLimit(.minutes(1)))
    func offlineHTTPFlowsAndRetry() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'secret-token-v1', 100, 100);")
            }

            let host = "mock-\(UUID().uuidString.lowercased()).dooray.com"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let (scheduledRetries, retryScheduled) = AsyncStream<TimeInterval>.makeStream()
            defer { retryScheduled.finish() }
            final class SignalingScheduler: @unchecked Sendable, SchedulerPort {
                let base: FakeScheduler
                let onScheduleOnce: @Sendable (TimeInterval) -> Void
                init(base: FakeScheduler, onScheduleOnce: @escaping @Sendable (TimeInterval) -> Void) {
                    self.base = base
                    self.onScheduleOnce = onScheduleOnce
                }
                func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
                    let token = base.scheduleOnce(after: delay, action: action)
                    onScheduleOnce(delay)
                    return token
                }
                func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
                    base.scheduleRepeating(interval: interval, action: action)
                }
            }
            let baseScheduler = FakeScheduler(clock: clock)
            let scheduler = SignalingScheduler(base: baseScheduler) { delay in
                retryScheduled.yield(delay)
            }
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
            let serverState = MockServerState()

            StubURLProtocol.register(host: host) { request in
                let cookieHeader = request.value(forHTTPHeaderField: "Cookie") ?? ""
                let currentPhase = serverState.nextRequest(cookieHeader: cookieHeader)

                let url = request.url!
                if url.pathComponents.contains("file") {
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        url.lastPathComponent == "81" ? Self.png : Self.gif
                    )
                }
                switch currentPhase {
                case 0:
                    // First attempt returns a page without the row; 1.0s retry returns it (HTTP 200)
                    let emptyPayload = "{\"result\":{\"content\":{\"logs\":[]}}}"
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        Data(emptyPayload.utf8)
                    )
                case 1:
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        try Self.logsPage([Self.photoRow(1, in: "55501", file: "81")])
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
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        try Self.logsPage([Self.photoRow(2, in: "55501", file: "82")])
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
            let notif1 = Self.photo(1, in: "55501", at: baseTime)
            #expect(enricher.shouldEnrich(notif1))

            let (resultStream, resultSink) = AsyncStream<NotificationAttachment?>.makeStream()
            defer { resultSink.finish() }
            enricher.enrich(notification: notif1, channelId: "55501") { _, att in
                resultSink.yield(att)
                resultSink.finish()
            }
            let retryTask = Task {
                for await delay in scheduledRetries where abs(delay - 1.0) < 0.001 {
                    baseScheduler.advance(by: 1.0)
                    break
                }
            }
            defer { retryTask.cancel() }
            var resultIter = resultStream.makeAsyncIterator()
            let retryResult = await resultIter.next() ?? nil
            #expect(retryResult?.previewData == Self.png)

            // 2. HTTP 302 invalidates cached v1 cookie and immediately retries with fresh v2 cookie
            serverState.setPhase(2)
            let notif2 = Self.photo(2, in: "55501", at: baseTime)
            let redirectRecovered: NotificationAttachment? = await withCheckedContinuation { cont in
                enricher.enrich(notification: notif2, channelId: "55501") { _, att in
                    cont.resume(returning: att)
                }
            }
            #expect(redirectRecovered?.previewData == Self.gif)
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
            let scheduler = FakeScheduler(clock: clock)

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config, delegate: NoRedirectTestDelegate(), delegateQueue: nil)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }

            // Deliveries are enriched one at a time, so the n-th page holds the n-th message.
            let pages = LockedBox(Int64(0))
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                let data = url.lastPathComponent == "logs"
                    ? try Self.logsPage([Self.photoRow(pages.withLock { $0 += 1; return $0 }, in: "55501")])
                    : Self.png
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, data)
            }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            for seq in 1...305 {
                let notif = Self.photo(Int64(seq), in: "55501", at: clock.now())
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

    @Test("Step 4 audit: retry completion fires with nil even if enricher deallocates before retry timer", .timeLimit(.minutes(1)))
    func retryCompletionFiresOnDeinit() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'tok', 100, 100);")
            }

            let host = "mock-\(UUID().uuidString.lowercased()).dooray.com"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let baseScheduler = FakeScheduler(clock: clock)
            let (scheduledDelays, delaySink) = AsyncStream<TimeInterval>.makeStream()
            defer { delaySink.finish() }
            final class RetryDelayScheduler: @unchecked Sendable, SchedulerPort {
                let base: FakeScheduler
                let onScheduleOnce: @Sendable (TimeInterval) -> Void
                init(base: FakeScheduler, onScheduleOnce: @escaping @Sendable (TimeInterval) -> Void) {
                    self.base = base
                    self.onScheduleOnce = onScheduleOnce
                }
                func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
                    let token = base.scheduleOnce(after: delay, action: action)
                    onScheduleOnce(delay)
                    return token
                }
                func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
                    base.scheduleRepeating(interval: interval, action: action)
                }
            }
            let scheduler = RetryDelayScheduler(base: baseScheduler) { delaySink.yield($0) }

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
                let notif = Self.photo(1, in: "55501", at: clock.now())
                enricher.enrich(notification: notif, channelId: "55501") { _, att in
                    result.record(att)
                }
                for await delay in scheduledDelays where abs(delay - 1.0) < 0.001 {
                    break
                }
                #expect(enricher.hasPendingRetryForTesting)
            }

            // Enricher is now deallocated; advancing scheduler must still invoke completion(nil)
            baseScheduler.advance(by: 1.0)
            #expect(result.called)
            #expect(result.att == nil)
        }
    }

    @Test("shouldEnrich accepts only a sequenced media message, and extractAttachment fills preview text from secondary attachments")
    func mediaEnrichAndSecondaryAttachmentPreview() {
        let enricher = DoorayAttachmentEnricher()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let photo = Self.photo(1, in: "55501", at: date)
        #expect(enricher.shouldEnrich(photo))
        var unsequenced = photo
        unsequenced.channelSeq = nil
        #expect(!enricher.shouldEnrich(unsequenced))
        let alert = DoorayNotification(title: "운영 현황 (플랫폼실)", subtitle: nil, body: "Alert Monitor", priority: .bot,
                                       deliveredDate: date, isTest: false, channelId: "55501", channelSeq: 2)
        #expect(!enricher.shouldEnrich(alert))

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

    @Test("Step 1: DoorayAttachmentEnricher coalesces concurrent channel requests and negative-caches cookie misses", .timeLimit(.minutes(1)))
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

            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                guard url.lastPathComponent == "logs" else { return (resp, url.lastPathComponent == "81" ? Self.png : Self.gif) }
                httpCalls.withLock { $0 += 1 }
                return (resp, try Self.logsPage([Self.photoRow(1, in: "7701", file: "81"), Self.photoRow(2, in: "7701", file: "82")]))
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

            let n1 = Self.photo(1, in: "7701", at: clock.now())
            let n2 = Self.photo(2, in: "7701", at: clock.now().addingTimeInterval(0.1))

            let results = LockedArray<(UUID, Data?)>()
            let (coalesceDone, coalesceSink) = AsyncStream<Void>.makeStream()
            enricher.enrich(notification: n1, channelId: "7701") { id, att in
                results.append((id, att?.previewData))
                coalesceSink.yield(())
            }
            enricher.enrich(notification: n2, channelId: "7701") { id, att in
                results.append((id, att?.previewData))
                coalesceSink.yield(())
            }

            var coalesceIter = coalesceDone.makeAsyncIterator()
            _ = await coalesceIter.next()
            _ = await coalesceIter.next()
            coalesceSink.finish()
            #expect(Dictionary(uniqueKeysWithValues: results.elements.map { ($0.0, $0.1) }) == [n1.id: Self.png, n2.id: Self.gif])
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

            // A later delivery within the page's 2.5s lifetime still fetches fresh WAPI logs
            let delayedHost = "cache-miss-\(UUID().uuidString.lowercased()).example.dooray.com"
            let delayedCalls = LockedBox(0)
            StubURLProtocol.register(host: delayedHost) { request in
                let url = request.url!
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                guard url.lastPathComponent == "logs" else { return (resp, url.lastPathComponent == "81" ? Self.png : Self.gif) }
                let callIdx = delayedCalls.withLock {
                    $0 += 1
                    return $0
                }
                let row = callIdx == 1 ? Self.photoRow(1, in: "7702", file: "81") : Self.photoRow(2, in: "7702", file: "82")
                return (resp, try Self.logsPage([row]))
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
            let d1 = Self.photo(1, in: "7702", at: clock.now())
            let d2 = Self.photo(2, in: "7702", at: clock.now().addingTimeInterval(0.2))

            let delayedPreview1: Data? = await withCheckedContinuation { cont in
                delayedEnricher.enrich(notification: d1, channelId: "7702") { _, att in
                    cont.resume(returning: att?.previewData)
                }
            }
            #expect(delayedPreview1 == Self.png)

            clock.advance(by: 0.2)
            let delayedPreview2: Data? = await withCheckedContinuation { cont in
                delayedEnricher.enrich(notification: d2, channelId: "7702") { _, att in
                    cont.resume(returning: att?.previewData)
                }
            }
            #expect(delayedPreview2 == Self.gif)
            #expect(delayedCalls.value == 2)

            // Concurrent duplicate enrich calls for same notification ID must deliver to BOTH callers once,
            // and cookie DB update within 60s TTL must invalidate cached cookie immediately.
            let dupHost = "dup-\(UUID().uuidString.lowercased()).example.dooray.com"
            let dupFetchCount = LockedBox(0)
            let observedDupCookies = LockedArray<String>()
            let (firstReqStream, firstReqSink) = AsyncStream<Void>.makeStream()
            let releaseFirstRequest = DispatchSemaphore(value: 0)
            StubURLProtocol.register(host: dupHost) { request in
                let url = request.url!
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                if let cookie = request.value(forHTTPHeaderField: "Cookie") {
                    observedDupCookies.append(cookie)
                }
                guard url.lastPathComponent == "logs" else { return (resp, Self.png) }
                let attempt = dupFetchCount.withLock {
                    $0 += 1
                    return $0
                }
                if attempt == 1 {
                    firstReqSink.yield(())
                    _ = releaseFirstRequest.wait(timeout: .now() + 30)
                }
                return (resp, try Self.logsPage([Self.photoRow(1, in: "7799")]))
            }
            defer {
                firstReqSink.finish()
                releaseFirstRequest.signal()
                StubURLProtocol.unregister(host: dupHost)
            }

            let dupEnricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: dupHost),
                session: session,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let dupNotif = Self.photo(1, in: "7799", at: clock.now())
            let cb1Calls = LockedBox(0)
            let cb2Calls = LockedBox(0)
            let cb1Preview = LockedBox<Data?>(nil)
            let cb2Preview = LockedBox<Data?>(nil)
            let (dupDoneStream, dupDoneSink) = AsyncStream<Void>.makeStream()
            dupEnricher.enrich(notification: dupNotif, channelId: "7799") { _, att in
                cb1Calls.withLock { $0 += 1 }
                cb1Preview.withLock { $0 = att?.previewData }
                dupDoneSink.yield(())
            }
            var firstIter = firstReqStream.makeAsyncIterator()
            _ = await firstIter.next()
            dupEnricher.enrich(notification: dupNotif, channelId: "7799") { _, att in
                cb2Calls.withLock { $0 += 1 }
                cb2Preview.withLock { $0 = att?.previewData }
                dupDoneSink.yield(())
            }
            releaseFirstRequest.signal()
            var dupDoneIter = dupDoneStream.makeAsyncIterator()
            _ = await dupDoneIter.next()
            _ = await dupDoneIter.next()
            dupDoneSink.finish()
            #expect(cb1Calls.value == 1)
            #expect(cb2Calls.value == 1)
            #expect(cb1Preview.value == Self.png)
            #expect(cb2Preview.value == Self.png)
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

    @Test("A cached channel-log page honors a subsequent smaller limit")
    func cachedChannelLogsHonorSmallerLimit() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'test', 100, 100);")
            }
            let host = "smaller-log-limit.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let requests = LockedArray<Int>()
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                let limit = url.query.flatMap { Int($0.dropFirst("limit=".count)) } ?? 0
                requests.append(limit)
                let logs = (1...10).suffix(limit).map { seq -> [String: Any] in
                    ["seq": seq, "sentAt": 1_800_000_000_000, "text": "Reply \(seq)"]
                }
                let payload = ["result": ["content": ["hasPrev": limit < 10, "logs": logs]]]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, logCacheUptime: { clock.now().timeIntervalSinceReferenceDate },
                scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            func fetch(_ limit: Int, bypass: Bool) async -> DoorayChannelLogsPage? {
                await withCheckedContinuation { continuation in
                    enricher.fetchRecentChannelLogs(channelId: "1", limit: limit, bypassLogCache: bypass) {
                        continuation.resume(returning: $0)
                    }
                }
            }

            let original = try #require(await fetch(10, bypass: false))
            try #require(original.entries.map(\.seq) == Array(1...10))
            #expect(await fetch(10, bypass: false) == original)
            #expect(requests.elements == [10])
            let cached = try #require(await fetch(5, bypass: false))
            let uncached = try #require(await fetch(5, bypass: true))
            let uncachedSequences = uncached.entries.map(\.seq)
            #expect(requests.elements.last == 5)
            #expect(uncachedSequences == Array(6...10))
            #expect(cached.entries.map(\.seq) == uncachedSequences)
            #expect(!original.hasPrev)
            #expect(cached.hasPrev)
        }
    }

    private enum ChannelLogReuse: CaseIterable {
        case fresh, expired, expiredBeforeCallback
    }

    @Test("Log pages remain reusable only until their elapsed deadline",
          arguments: ChannelLogReuse.allCases)
    private func channelLogFreshness(reuse: ChannelLogReuse) async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'fixture', 100, 100);")
            }
            let host = "bot-log-freshness-\(UUID().uuidString.lowercased()).dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: date)
            // Short dispatch deadlines advance independently of the wall clock.
            let elapsed = FakeClock(initialDate: date)
            let scheduler = FakeScheduler(clock: elapsed)
            let requests = LockedBox(0)
            StubURLProtocol.register(host: host) { request in
                let count = requests.withLock { $0 += 1; return $0 }
                let title = count == 1 ? "Original status" : "Corrected status"
                let payload = #"{"result":{"content":{"logs":[{"id":"42","seq":1,"sentAt":1800000000000,"text":"Deployment status","attachments":[{"title":"\#(title)"}]}]}}}"#
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(payload.utf8)
                )
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, logCacheUptime: { elapsed.now().timeIntervalSinceReferenceDate },
                scheduler: scheduler, callbackQueue: nil
            )
            let warm: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: "42", bypassLogCache: true) {
                    continuation.resume(returning: $0)
                }
            }
            try #require(warm?.entries.first?.attachment?.title == "Original status")

            if reuse != .fresh { clock.advance(by: -60) }
            switch reuse {
            case .fresh:
                break
            case .expired:
                scheduler.advance(by: 3)
                #expect(enricher.cachedLogCountForTesting == 0)
            case .expiredBeforeCallback:
                // Queue work may arrive before the expiry callback; lookup still checks the deadline.
                elapsed.advance(by: 3)
            }
            let fetched: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: "42", bypassLogCache: false) {
                    continuation.resume(returning: $0)
                }
            }
            #expect(fetched?.entries.first?.attachment?.title == (reuse == .fresh ? "Original status" : "Corrected status"))
            #expect(requests.value == (reuse == .fresh ? 1 : 2))
        }
    }

    @Test("Channel logs expire while idle, cap retained bytes, and still deliver oversized pages")
    func boundedChannelLogs() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'test', 100, 100);")
            }
            let host = "bounded-logs.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                let id = url.deletingLastPathComponent().lastPathComponent
                requests.append(id)
                let padding = id == "99" ? 2_097_152 : (id == "97" || id == "98" ? 1_048_576 : 0)
                var data = Data(#"{"result":{"content":{"hasPrev":true,"logs":[{"seq":3,"sentAt":1800000000000,"text":"reply"}]}}}"#.utf8)
                data.append(Data(repeating: 32, count: padding))
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, logCacheUptime: { clock.now().timeIntervalSinceReferenceDate },
                scheduler: scheduler, callbackQueue: nil
            )
            func fetch(_ id: String, limit: Int = 5) async -> DoorayChannelLogsPage? {
                await withCheckedContinuation { continuation in
                    enricher.fetchRecentChannelLogs(channelId: id, limit: limit, bypassLogCache: false) {
                        continuation.resume(returning: $0)
                    }
                }
            }
            let original = try #require(await fetch("1"))
            #expect(original.hasPrev && original.entries.first?.seq == 3)
            #expect(await fetch("1") == original)
            #expect(requests.count == 1)
            scheduler.advance(by: 1)
            _ = await fetch("2")
            scheduler.advance(by: 1.5)
            #expect(enricher.cachedLogCountForTesting == 1)
            _ = await fetch("2")
            #expect(requests.count == 2)
            scheduler.advance(by: 1)
            #expect(enricher.cachedLogCountForTesting == 0)
            for id in 1...41 { _ = await fetch(String(id)) }
            #expect(enricher.cachedLogCountForTesting == 40)
            _ = await fetch("41")
            #expect(requests.count == 43)
            _ = await fetch("1")
            #expect(requests.count == 44)
            _ = await fetch("97")
            _ = await fetch("98")
            #expect(enricher.cachedLogCountForTesting == 1)
            _ = await fetch("98")
            #expect(requests.count == 46)
            for _ in 0..<2 {
                #expect(await fetch("99")?.entries.first?.seq == 3)
            }
            #expect(requests.count == 48)
            #expect(enricher.cachedLogCountForTesting == 1)
            enricher.purgeCachesOnMemoryPressure(critical: false)
            #expect(enricher.cachedLogCountForTesting == 0)
            #expect(scheduler.pendingCount == 0)

            weak var released: DoorayAttachmentEnricher?
            do {
                let owner = DoorayAttachmentEnricher(
                    cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                    session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
                )
                released = owner
                let page: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                    owner.fetchRecentChannelLogs(channelId: "1") { continuation.resume(returning: $0) }
                }
                #expect(page == original)
                #expect(owner.cachedLogCountForTesting == 1)
            }
            #expect(released == nil)
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("A purge during a fetch drops that fetch's stale cache write", .timeLimit(.minutes(1)))
    func purgeDropsStaleCacheWrite() async throws {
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

            // Stale fetch after purgeCachesOnMemoryPressure must NOT repopulate channelLogsCache
            let fetchCount = LockedBox(0)
            let sem = DispatchSemaphore(value: 0)
            let (firstFetchEntered, firstFetchEnteredSink) = AsyncStream<Void>.makeStream()
            let payload = """
            {"result":{"content":{"hasPrev":false,"logs":[{"id":"1","channelId":"8801","seq":1,"type":0,"sentAt":\(Int64(baseTime.timeIntervalSince1970 * 1000)),"text":"테스트 본문","attachments":[{"title":"구버전 첨부","text":"본문"}]}]}}}
            """
            StubURLProtocol.register(host: host) { request in
                let count = fetchCount.withLock { $0 += 1; return $0 }
                if count == 1 {
                    firstFetchEnteredSink.yield(())
                    _ = sem.wait(timeout: .now() + 30)
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(payload.utf8))
            }
            defer {
                firstFetchEnteredSink.finish()
                sem.signal()
                StubURLProtocol.unregister(host: host)
            }

            let (req1Stream, req1Sink) = AsyncStream<Void>.makeStream()
            enricher.fetchRecentChannelLogs(channelId: "8801", limit: 5, bypassLogCache: false) { _ in
                req1Sink.yield(())
                req1Sink.finish()
            }
            var enteredIter = firstFetchEntered.makeAsyncIterator()
            _ = await enteredIter.next()
            enricher.purgeCachesOnMemoryPressure(critical: false)
            sem.signal()
            var req1Iter = req1Stream.makeAsyncIterator()
            _ = await req1Iter.next()

            let (req2Stream, req2Sink) = AsyncStream<Void>.makeStream()
            enricher.fetchRecentChannelLogs(channelId: "8801", limit: 5, bypassLogCache: false) { _ in
                req2Sink.yield(())
                req2Sink.finish()
            }
            var req2Iter = req2Stream.makeAsyncIterator()
            _ = await req2Iter.next()
            #expect(fetchCount.value == 2)
        }
    }

    private final class DeferredWAPIResponse: URLProtocol {
        struct Response: @unchecked Sendable {
            let transport: DeferredWAPIResponse

            func send(_ body: String) { send(Data(body.utf8)) }

            func send(_ data: Data, status: Int = 200) {
                let response = HTTPURLResponse(url: transport.request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                transport.client?.urlProtocol(transport, didReceive: response, cacheStoragePolicy: .notAllowed)
                transport.client?.urlProtocol(transport, didLoad: data)
                transport.client?.urlProtocolDidFinishLoading(transport)
            }

            func fail(_ code: URLError.Code) {
                transport.client?.urlProtocol(transport, didFailWithError: URLError(code))
            }
        }

        static let enrichmentHost = "delayed-enrichment.dooray.com"
        static let offlineHost = "offline-details.dooray.com"
        static let formerTenantHost = "former-detail-tenant.example.invalid"
        static let saturatedTenantHost = "saturated-detail-tenant.example.invalid"
        static let sameHostDetails = "held-account-detail.example.invalid"
        static let sameHostLogsAndNames = "held-account-logs-names.example.invalid"
        static let enrichment = AsyncStream<Response>.makeStream()
        static let offline = AsyncStream<Response>.makeStream()
        static let formerTenant = AsyncStream<Response>.makeStream()
        static let saturated = AsyncStream<Response>.makeStream()
        static let sameAccountHost = AsyncStream<Response>.makeStream()
        static let sameAccountLogsAndNames = AsyncStream<Response>.makeStream()
        static let held = LockedBox<[String: @Sendable (Response) -> Void]>([:])

        override class func canInit(with request: URLRequest) -> Bool {
            held.withLock { $0[request.url?.host ?? ""] != nil }
                || request.url?.host == enrichmentHost || request.url?.host == formerTenantHost
                || request.url?.host == saturatedTenantHost || request.url?.host == sameHostDetails
                || request.url?.host == sameHostLogsAndNames
                || (request.url?.host == offlineHost && request.url?.lastPathComponent == "30")
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = Response(transport: self)
            if let handler = Self.held.withLock({ $0[request.url?.host ?? ""] }) {
                handler(response)
                return
            }
            switch request.url?.host {
            case Self.enrichmentHost: Self.enrichment.continuation.yield(response)
            case Self.formerTenantHost: Self.formerTenant.continuation.yield(response)
            case Self.saturatedTenantHost: Self.saturated.continuation.yield(response)
            case Self.sameHostDetails: Self.sameAccountHost.continuation.yield(response)
            case Self.sameHostLogsAndNames: Self.sameAccountLogsAndNames.continuation.yield(response)
            default: Self.offline.continuation.yield(response)
            }
        }

        override func stopLoading() {}
    }

    @Test("A late page after a critical purge cannot complete a replacement for the same notification",
          .timeLimit(.minutes(1)))
    func staleEnrichmentDoesNotCompleteReplacement() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'test', 100, 100);")
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DeferredWAPIResponse.self, StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: DeferredWAPIResponse.enrichmentHost),
                session: session, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let notification = Self.photo(1, in: "700", at: clock.now())
            func payload(file: String) throws -> Data { try Self.logsPage([Self.photoRow(1, in: "700", file: file)]) }

            let originalResults = LockedArray<Data?>()
            enricher.enrich(notification: notification, channelId: "700") { _, attachment in
                originalResults.append(attachment?.previewData)
            }
            var requests = DeferredWAPIResponse.enrichment.stream.makeAsyncIterator()
            let original = try #require(await requests.next())

            // A coalesced ordinary reader is a barrier for the old response on the enrichment queue.
            let (oldPages, oldPage) = AsyncStream<DoorayChannelLogsPage?>.makeStream()
            enricher.fetchRecentChannelLogs(channelId: "700", limit: 10, bypassLogCache: true) {
                oldPage.yield($0)
                oldPage.finish()
            }
            enricher.purgeCachesOnMemoryPressure(critical: true)
            _ = enricher.attemptedCountForTesting
            #expect(originalResults.elements == [nil])

            let replacementResults = LockedArray<Data?>()
            let (results, result) = AsyncStream<Data?>.makeStream()
            enricher.enrich(notification: notification, channelId: "700") { _, attachment in
                replacementResults.append(attachment?.previewData)
                result.yield(attachment?.previewData)
            }
            _ = enricher.attemptedCountForTesting
            original.send(try payload(file: "81"))
            var pages = oldPages.makeAsyncIterator()
            #expect(await pages.next().flatMap { $0 }?.entries.first?.seq == 1)
            _ = enricher.attemptedCountForTesting
            try #require(replacementResults.isEmpty)

            let replacement = try #require(await requests.next())
            replacement.send(try payload(file: "82"))
            let picture = try #require(await requests.next())
            #expect(picture.transport.request.url?.lastPathComponent == "82")
            picture.send(Self.png)
            var completions = results.makeAsyncIterator()
            #expect(await completions.next().flatMap { $0 } == Self.png)
            _ = enricher.attemptedCountForTesting
            #expect(originalResults.elements == [nil])
            #expect(replacementResults.elements == [Self.png])
        }
    }

    @Test("Thread details parse references and files; member resolution batches and caches", .timeLimit(.minutes(1)))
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
            let diagnosticLog = StubLogger()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                clock: clock,
                scheduler: FakeScheduler(clock: clock),
                logger: diagnosticLog,
                callbackQueue: nil
            )

            let requestsSeen = LockedArray<String>()
            let t1Ms = Int64(baseTime.addingTimeInterval(-60).timeIntervalSince1970 * 1000)
            let t2Ms = Int64(baseTime.timeIntervalSince1970 * 1000)
            let firstThread = #"""
                  {
                    "type": "thread",
                    "channelId": "7001001",
                    "parentChannelId": "5001001",
                    "memberId": "9001", "members": ["9001", "9002"],
                    "parentChannelLogId": "8001001",
                    "threadLogs": ["8001002", "8001003", "8001004", "8002002", "8001006", "8001010", "8001011"],
                    "title": "{\"type\":\"createChannel\",\"createChannel\":{\"host\":\"9001\"}}",
                    "seq": 8,
                    "readSeq": 3,
                    "unreadCount": 5,
                    "updatedAt": true
                  }
            """#
            let secondThread = #"""
                  {
                    "type": "thread",
                    "channelId": "7001002",
                    "parentChannelId": "5001002",
                    "memberId": "9001", "members": ["90010", "9002"],
                    "parentChannelLogId": "8002001",
                    "threadLogs": ["8002002"],
                    "title": "{\"type\":\"joinMember\",\"example\":true}",
                    "seq": 2,
                    "readSeq": 2,
                    "unreadCount": 0,
                    "updatedAt": \#(t1Ms)
                  }
            """#
            func threadPayload(_ content: String) -> Data {
                Data(#"""
            {
              "result": {
                "content": \#(content),
                "references": {
                  "channelMap": {
                    "5001001": {"channelId": "5001001", "title": "[팀] 서비스 배포", "type": "private"},
                    "5001002": {"channelId": "5001002", "title": "", "opponentId": "9002", "type": "direct"}
                  },
                  "channelLogMap": {
                    "8001001": {"id": "8001001", "channelId": "5001001", "seq": 10, "type": 10, "senderId": "9001", "sentAt": \#(t1Ms), "text": "{\"type\":0,\"text\":\"검토: 완료\"}"},
                    "8001002": {"id": "8001002", "channelId": "7001001", "seq": 4, "type": 10, "senderId": "9002", "sentAt": \#(t2Ms - 5000), "text": "  {\"type\":0,\"text\":\"첫 줄\\n\\\"다음 줄\\\" [@예시](dooray://123/members/9001 \\\"member\\\")\"}  "},
                    "8001003": {"id": "8001003", "channelId": "7001001", "seq": 5, "type": 4, "senderId": "9003", "sentAt": \#(t2Ms), "text": "deploy.png", "file": {"fileName": "deploy.png", "mimeType": "image/png"}},
                    "8001004": {"id": "8001004", "channelId": "7001001", "seq": 6, "type": 1, "sentAt": \#(t2Ms), "text": "{\"type\":\"sampleChannel\",\"sampleChannel\":{\"host\":123}}", "attachments": [{"title":"표시하면 안 되는 첨부"}], "file": {"fileName": "event.png", "mimeType": "image/png"}},
                    "8001005": {"id": "8001005", "channelId": "7001001", "seq": 7, "type": 5, "sentAt": \#(t2Ms), "text": "{\"stickerPackId\":12,\"stickerId\":\"01\"}"},
                    "8001006": {"seq": 8, "type": 0, "sentAt": \#(t2Ms), "text": "{\"type\":\"sampleChannel\",\"sampleChannel\":{\"host\":true}}"},
                    "8001010": {"channelId": null, "seq": 8, "sentAt": \#(t2Ms), "text": "Wrong null reference"},
                    "8001011": {"channelId": 7001001, "seq": 8, "sentAt": \#(t2Ms), "text": "Wrong numeric reference"},
                    "8001012": {"channelId": "7001001", "seq": 9, "sentAt": false, "text": "Invalid reply time"},
                    "8002001": {"id": "8002001", "channelId": "5001002", "seq": 4, "type": 1, "senderId": "9002", "sentAt": \#(t1Ms), "text": "{\"type\":\"joinMember\",\"joinMember\":{\"host\":\"9002\",\"members\":[\"9001\"]}}", "attachments": [{"title":"표시하면 안 되는 원글"}]},
                    "8002002": {"id": "8002002", "channelId": "7001002", "seq": 2, "type": 4, "senderId": "9002", "sentAt": \#(t1Ms), "text": "report.pdf", "file": {"fileName": "report.pdf", "mimeType": "application/pdf"}}
                  }
                }
              }
            }
            """#.utf8)
            }
            let detailPayloads = [
                "/messenger/v1/api/channel/7001001": threadPayload(firstThread),
                "/messenger/v1/api/channel/7001002": threadPayload(secondThread),
            ]
            let logsPayload = #"""
            {"result":{"content":{"logs":[
              {"seq":1,"type":1,"sentAt":\#(t1Ms),"text":"{\"type\":\"translate\",\"translate\":true}"},
              {"id":"8001007","seq":2,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"[@예시](dooray://123/members/9001 \\\"member\\\") [@예시](dooray://123/members/90010)\\n\\\"확인\\\"\"}"},
              {"id":"8001008","seq":3,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"잘린 본문\""},
              {"id":"8001009","seq":4,"sentAt":\#(t2Ms),"text":"발신자가 대화방에 초대했습니다"},
              {"seq":5,"type":4,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"파일 설명\"}","file":{"fileName":"sample.csv","mimeType":"text/csv"}},
              {"seq":6,"type":0,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"사진 설명\"}","file":{"fileName":"sample.png","mimeType":"image/png"},"sender":{"bot":{"name":"사진 앱"}}},
              {"seq":7,"type":0,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"봇 본문\"}","bot":{"name":"예시 봇"}},
              {"seq":8,"type":5,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"스티커 본문\"}"},
              {"seq":9,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":2,\"text\":\"본문\",\"extra\":true}"},
              {"seq":10,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":false,\"text\":\"본문\"}"},
              {"seq":11,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":\"0\",\"text\":\"본문\"}"},
              {"seq":12,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":1,\"text\":\"본문\"}"},
              {"seq":13,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"   \"}"},
              {"seq":14,"sentAt":\#(t2Ms),"text":"```\n{\"type\":0,\"text\":\"[@팀](dooray://123/members/45)\"}\n```"},
              {"seq":15,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"{\\\"type\\\":0,\\\"text\\\":\\\"안쪽 본문\\\"}\"}"},
              {"seq":16,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"{\\\"type\\\":\\\"sampleChannel\\\",\\\"sampleChannel\\\":{\\\"host\\\":123}}\"}"},
              {"seq":17,"type":10,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"감사합니다.\"}"},
              {"seq":18,"type":10,"sentAt":\#(t2Ms),"text":"일반 답글"},
              {"seq":19,"type":97,"sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"private-example\"}"},
              {"seq":20,"type":"newFormat","sentAt":\#(t2Ms),"text":"{\"type\":0,\"text\":\"unknown format\"}"}
            ]}}}
            """#
            let memberPayload = """
            {
              "result": {
                "contents": [
                  {"id": "9001", "name": "김개발"},
                  {"id": "9002", "name": "박리드"},
                  {"id": "9003", "name": "이디자인"},
                  {"id": "9004", "name": "테스트 상대"},
                  {"id": "9004", "name": "다른 이름"},
                  {"id": "9004", "name": "테스트 상대"}
                ]
              }
            }
            """

            let releaseDetails = DispatchSemaphore(value: 0)
            StubURLProtocol.register(host: host) { request in
                let pathAndQuery = (request.url?.path ?? "") + (request.url?.query.map { "?\($0)" } ?? "")
                requestsSeen.append(pathAndQuery)
                let data: Data?
                if pathAndQuery.hasPrefix("/messenger/v1/api/channel/7001001/logs") {
                    data = Data(logsPayload.utf8)
                } else if pathAndQuery.hasPrefix("/messenger/v1/api/channel/7001002/logs") {
                    data = Data(#"""
                    {"result":{"content":{"logs":[
                      {"text":"Older attachment","channelId":"7001002","attachments":[{"title":"Older"}]},
                      {"text":"Expected attachment","attachments":[{"title":"Expected"}]},
                      {"text":"Wrong attachment","channelId":"7001001","attachments":[{"title":"Wrong"}]},
                      {"text":"Null attachment","channelId":null,"attachments":[{"title":"Null"}]},
                      {"text":"Numeric attachment","channelId":7001002,"attachments":[{"title":"Numeric"}]}
                    ]}}}
                    """#.utf8)
                } else if pathAndQuery.hasPrefix("/v2/wapi/members?") {
                    data = Data(memberPayload.utf8)
                } else {
                    data = detailPayloads[pathAndQuery]
                    if data != nil, releaseDetails.wait(timeout: .now() + 30) == .timedOut {
                        throw URLError(.timedOut)
                    }
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: data != nil ? 200 : 404, httpVersion: nil, headerFields: nil)!
                return (resp, data ?? Data())
            }
            defer { StubURLProtocol.unregister(host: host) }

            let snap1 = LockedBox<DoorayThreadChannelsSnapshot?>(nil)
            let snap2 = LockedBox<DoorayThreadChannelsSnapshot?>(nil)
            let (snapStream, snapSink) = AsyncStream<Void>.makeStream()
            enricher.fetchThreadChannels(channelIds: ["7001001", "7001001", "7001002", "7001003"]) { snap in
                snap1.withLock { $0 = snap }
                snapSink.yield(())
            }
            enricher.fetchThreadChannels(channelIds: ["7001002", "7001001"]) { snap in
                snap2.withLock { $0 = snap }
                snapSink.yield(())
            }
            _ = enricher.attemptedCountForTesting // Drain both registrations before replying.
            for _ in 0..<2 { releaseDetails.signal() }

            var snapIter = snapStream.makeAsyncIterator()
            _ = await snapIter.next()
            _ = await snapIter.next()
            snapSink.finish()
            let snapshot = try #require(snap1.value)
            #expect(snapshot.failedChannelIds == ["7001003"])
            #expect(snap2.value?.threads == snapshot.threads)
            #expect(snap2.value?.failedChannelIds.isEmpty == true)
            #expect(snapshot.threads.count == 2)
            #expect(snapshot.threads[0].channelId == "7001001")
            #expect(snapshot.threads[0].isFollowing)
            #expect(snapshot.threads[0].viewerId == "9001")
            #expect(snapshot.threads[0].updatedAt == baseTime)
            #expect(!snapshot.threads[1].isFollowing)
            #expect(snapshot.threads[1].updatedAt == baseTime.addingTimeInterval(-60))
            #expect(snapshot.threads[0].parentChannelTitle == "[팀] 서비스 배포")
            #expect(snapshot.threads[0].rootMessageText == "검토: 완료")
            #expect(snapshot.threads[0].title == #"{"type":"createChannel","createChannel":{"host":"9001"}}"#)
            let firstEntries = snapshot.threads[0].recentEntries
            #expect(firstEntries.map(\.seq) == [4, 5, 6, 7, 8])
            #expect(firstEntries.map(\.displayText) == [
                "첫 줄\n\"다음 줄\" @예시", "[사진] deploy.png", "", "[스티커]",
                #"{"type":"sampleChannel","sampleChannel":{"host":true}}"#,
            ])
            let detailReply = try #require(firstEntries.first(where: { $0.seq == 4 }))
            #expect(detailReply.mentionedMemberIds == ["9001"])
            #expect(detailReply.id == "8001002")
            #expect(detailReply.senderId == "9002")
            let eventEntry = try #require(firstEntries.first(where: { $0.seq == 6 }))
            #expect(eventEntry.attachment == nil)
            #expect(eventEntry.fileName == nil)
            #expect(!eventEntry.isImageFile)
            #expect(firstEntries.last?.id == "8001006")
            #expect(snapshot.threads[1].parentChannelOpponentId == "9002")
            #expect(snapshot.threads[1].rootMessageText == nil)
            #expect(snapshot.threads[1].title == #"{"type":"joinMember","example":true}"#)
            #expect(snapshot.threads[1].recentEntries.map(\.displayText) == ["[파일] report.pdf"])
            #expect(requestsSeen.elements.sorted() == [
                "/messenger/v1/api/channel/7001001",
                "/messenger/v1/api/channel/7001002",
                "/messenger/v1/api/channel/7001003",
            ])

            let page: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: "7001001", limit: 20, bypassLogCache: true) {
                    continuation.resume(returning: $0)
                }
            }
            let logEntries = try #require(page?.entries)
            #expect(logEntries.map(\.seq) == Array(Int64(1)...20))
            #expect(logEntries.map(\.displayText) == [
                "",
                "@예시 @예시\n\"확인\"",
                "지원하지 않는 형식의 메시지",
                "발신자가 대화방에 초대했습니다",
                #"{"type":0,"text":"파일 설명"}"#,
                #"{"type":0,"text":"사진 설명"}"#,
                #"{"type":0,"text":"봇 본문"}"#,
                "[스티커]",
                "본문",
                "지원하지 않는 형식의 메시지",
                "지원하지 않는 형식의 메시지",
                "지원하지 않는 형식의 메시지",
                "",
                "```\n{\"type\":0,\"text\":\"[@팀](dooray://123/members/45)\"}\n```",
                #"{"type":0,"text":"안쪽 본문"}"#,
                #"{"type":"sampleChannel","sampleChannel":{"host":123}}"#,
                "감사합니다.",
                "일반 답글",
                "지원하지 않는 형식의 메시지",
                "지원하지 않는 형식의 메시지",
            ])
            let anomalies = diagnosticLog.messages.filter { $0.contains("event=messageAnomaly") }
            let unknownKinds = anomalies.filter { $0.contains("reason=unsupportedLogType") }
            #expect(unknownKinds.contains { $0.contains("count=2 reason=unsupportedLogType source=server") })
            #expect(unknownKinds.allSatisfy { !$0.contains("logType=") })
            #expect(anomalies.contains { $0.contains("reason=malformedEnvelope") })
            #expect(anomalies.filter { $0.contains("reason=unsupportedEnvelope") }.map {
                $0.split(separator: " ").first { $0.hasPrefix("count=") }.map(String.init)
            } == ["count=1", "count=2"])
            #expect(anomalies.allSatisfy {
                $0.contains("source=server") && !$0.contains("private-example") && !$0.contains("7001001")
                    && !$0.contains("9001") && !$0.contains("본문")
            })
            let recoveredReply = try #require(logEntries.first(where: { $0.seq == 2 }))
            #expect(recoveredReply.mentionedMemberIds == ["9001", "90010"])
            #expect(recoveredReply.id == "8001007")
            #expect(logEntries.first?.id == "7001001:1")
            #expect(logEntries.first(where: { $0.seq == 5 })?.fileName == "sample.csv")
            let photoByApp = try #require(logEntries.first { $0.seq == 6 })
            #expect(photoByApp.isImageFile && photoByApp.isBotMessage && photoByApp.senderName == "사진 앱")
            #expect(logEntries.first(where: { $0.seq == 7 })?.isBotMessage == true)
            #expect(logEntries.first(where: { $0.seq == 9 })?.isBotMessage == false)
            #expect(logEntries.filter { [4, 14, 19, 20].contains($0.seq) }.allSatisfy { !$0.hasKnownMessageType })

            #expect(enricher.probeLatestAttachment(channelId: "7001002")?.attachment.title == "Expected")

            // Batch resolveMemberNames (invalid non-digit IDs filtered out, valid IDs cached on reuse)
            let names1: [String: String] = await withCheckedContinuation { cont in
                enricher.resolveMemberNames(memberIds: ["9003", "bad-id", "9001", "9004", "9002"]) { map in
                    cont.resume(returning: map)
                }
            }
            #expect(names1 == ["9001": "김개발", "9002": "박리드", "9003": "이디자인"])
            let memberRequestsBeforeCache = requestsSeen.elements.filter { $0.hasPrefix("/v2/wapi/members") }.count
            #expect(memberRequestsBeforeCache == 1)
            #expect(requestsSeen.elements.contains("/v2/wapi/members?ids=9001,9002,9003,9004"))

            let names2: [String: String] = await withCheckedContinuation { cont in
                enricher.resolveMemberNames(memberIds: ["9002", "9003"]) { map in
                    cont.resume(returning: map)
                }
            }
            #expect(names2 == ["9002": "박리드", "9003": "이디자인"])
            #expect(requestsSeen.elements.filter { $0.hasPrefix("/v2/wapi/members") }.count == 1)

            // Purge critical clears memberNameCache
            enricher.purgeCachesOnMemoryPressure(critical: true)
            let names3: [String: String] = await withCheckedContinuation { cont in
                enricher.resolveMemberNames(memberIds: ["9001"]) { map in
                    cont.resume(returning: map)
                }
            }
            #expect(names3 == ["9001": "김개발"])
            #expect(requestsSeen.elements.filter { $0.hasPrefix("/v2/wapi/members") }.count == 2)
        }
    }

    @Test("Ordinary channels are not threads; invalid or failed detail responses do not produce an empty baseline")
    func threadDetailValidation() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'detail-test-cookie', 100, 100);")
            }
            let host = "detail-validation.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let requests = LockedArray<String>()
            let payloads = [
                "21": #"{"type":"direct","channelId":"21"}"#,
                "22": #"{"type":"thread","channelId":"21","parentChannelId":"90"}"#,
                "23": #"{"type":"thread","channelId":"23","parentChannelId":" 90"}"#,
                "25": #"{"type":"thread","channelId":"25","parentChannelId":"90"}"#,
            ]
            StubURLProtocol.register(host: host) { request in
                let id = request.url!.lastPathComponent
                requests.append(id)
                let content = payloads[id]
                let response = HTTPURLResponse(url: request.url!, statusCode: content != nil ? 200 : 500, httpVersion: nil, headerFields: nil)!
                return (response, content.map { Data("{\"result\":{\"content\":\($0)}}".utf8) } ?? Data())
            }
            defer { StubURLProtocol.unregister(host: host) }

            let log = dir.appendingPathComponent("details.log")
            let logger = ConsoleLogger(filePath: log.path)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, scheduler: FakeScheduler(clock: FakeClock()), logger: logger, callbackQueue: nil
            )
            func fetch(_ ids: [String]) async -> DoorayThreadChannelsSnapshot? {
                await withCheckedContinuation { continuation in
                    enricher.fetchThreadChannels(channelIds: ids) { continuation.resume(returning: $0) }
                }
            }

            #expect(await fetch([])?.threads == [])
            #expect(requests.elements.isEmpty)
            #expect(await fetch(["21"])?.threads == [])
            #expect(await fetch(["22"]) == nil)
            #expect(await fetch(["23"]) == nil)
            let ordinaryAndFailed = try #require(await fetch(["21", "24"]))
            #expect(ordinaryAndFailed.threads.isEmpty)
            #expect(ordinaryAndFailed.failedChannelIds == ["24"])
            #expect(ordinaryAndFailed.nonThreadChannelIds == ["21"])
            #expect(await fetch(["../21"]) == nil)
            let partial = try #require(await fetch(["21", "22", "24", "25"]))
            #expect(partial.threads.map(\.channelId) == ["25"])
            #expect(partial.threads.first?.isFollowing == false)
            #expect(partial.failedChannelIds == ["22", "24"])
            #expect(requests.elements.sorted() == ["21", "21", "21", "22", "22", "23", "24", "24", "25"])
            logger.flush()
            let rows = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("[memory]") }
            #expect(rows.contains { $0.contains("operation=threadDetailRequest ") })
            #expect(rows.contains { $0.contains("operation=wapiParse ") })
            #expect(!rows.contains { $0.contains("threadId=") || $0.contains(host) })
        }
    }

    @Test("Cookie lookup lifetimes follow elapsed time despite a wall-clock rollback", arguments: [false, true])
    func cookieLookupCacheLifetimes(hasSession: Bool) throws {
        try withTempDirectory { dir in
            let database = dir.appendingPathComponent("Cookies").path
            let host = "cache-lifetime.example.invalid"
            withTempSQLiteDB(at: database) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                if hasSession {
                    execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 100, 100);")
                }
            }
            let wall = FakeClock()
            let elapsed = FakeClock()
            let logger = StubLogger()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: database, clock: wall,
                logCacheUptime: { elapsed.now().timeIntervalSinceReferenceDate },
                logger: logger
            )
            let ttl: TimeInterval = hasSession ? 900 : 30
            func hasCachedSession() -> Bool { enricher.readSessionCookieForTesting(host: host) != nil }

            #expect(hasCachedSession() == hasSession)
            #expect(enricher.cookieSQLiteReadCountForTesting == 1)
            wall.set(wall.now().addingTimeInterval(-3_600))
            elapsed.advance(by: ttl - 1)
            #expect(hasCachedSession() == hasSession)
            #expect(enricher.cookieSQLiteReadCountForTesting == 1)
            elapsed.advance(by: 1)
            #expect(hasCachedSession() == hasSession)
            #expect(enricher.cookieSQLiteReadCountForTesting == 2)

            if !hasSession {
                #expect(logger.messages.filter { $0.contains("event=sessionCookieNotFound ") }.count == 1)
                elapsed.advance(by: 570)
                #expect(!hasCachedSession())
                #expect(logger.messages.filter { $0.contains("event=sessionCookieNotFound ") }.count == 2)
            }
        }
    }

    @Test("Offline transport bounds detail fan-out and reopens it by elapsed time or authorization", .timeLimit(.minutes(1)))
    func offlineThreadDetails() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'test', 100, 100);")
            }
            let host = DeferredWAPIResponse.offlineHost
            let clock = FakeClock()
            let elapsed = FakeClock()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DeferredWAPIResponse.self, StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let requests = LockedArray<String>()
            let online = LockedBox(false)
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                requests.append(url.lastPathComponent)
                guard online.value else { throw URLError(.notConnectedToInternet) }
                let content = url.lastPathComponent == "me"
                    ? #"{"id":"42","accessToken":"test","websocketUrl":"/socket"}"#
                    : #"{"type":"thread","channelId":"25","parentChannelId":"90"}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data("{\"result\":{\"content\":\(content)}}".utf8))
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, logCacheUptime: { elapsed.now().timeIntervalSinceReferenceDate },
                scheduler: FakeScheduler(clock: elapsed), callbackQueue: nil
            )
            func fetch(_ ids: [String]) async -> DoorayThreadChannelsSnapshot? {
                await withCheckedContinuation { continuation in
                    enricher.fetchThreadChannels(channelIds: ids) { continuation.resume(returning: $0) }
                }
            }
            #expect(await fetch((11...29).map(String.init)) == nil)
            let count = requests.count
            #expect((1...4).contains(count))
            #expect(await fetch(["25"]) == nil)
            #expect(requests.count == count)
            clock.set(clock.now().addingTimeInterval(-3_600))
            online.value = true
            elapsed.advance(by: 59)
            #expect(await fetch(["25"]) == nil)
            #expect(requests.count == count)
            elapsed.advance(by: 2)
            #expect(await fetch(["25"])?.threads.first?.channelId == "25")
            #expect(requests.count == count + 1)

            online.value = false
            #expect(await fetch(["25"]) == nil)
            #expect(requests.count == count + 2)
            online.value = true
            #expect(await enricher.authorizeThreadSocket() != nil)
            #expect(await fetch(["25"])?.threads.first?.channelId == "25")

            let (results, completed) = AsyncStream<DoorayThreadChannelsSnapshot?>.makeStream()
            enricher.fetchThreadChannels(channelIds: ["30"]) { completed.yield($0); completed.finish() }
            var pending = DeferredWAPIResponse.offline.stream.makeAsyncIterator()
            let late = try #require(await pending.next())
            #expect(await enricher.authorizeThreadSocket() != nil)
            late.fail(.notConnectedToInternet)
            for await result in results { #expect(result == nil) }
            #expect(await fetch(["25"])?.threads.first?.channelId == "25")
        }
    }

    @Test("Late responses cannot slow a new tenant or expose a removed tenant's results", .timeLimit(.minutes(1)))
    func lateOfflineThreadDetailDoesNotBackOffNewTenant() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            let statusFile = dir.appendingPathComponent("config.json")
            let formerHost = DeferredWAPIResponse.formerTenantHost
            let currentHost = "current-detail-tenant.example.invalid"
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(formerHost)', 'SESSION', 'fixture-a', 100, 100);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(currentHost)', 'SESSION', 'fixture-b', 100, 100);")
            }
            func selectTenant(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#
                    .write(to: statusFile, atomically: true, encoding: .utf8)
            }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DeferredWAPIResponse.self, StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: currentHost) { request in
                let url = try #require(request.url)
                let channelId = url.lastPathComponent
                requests.append(channelId)
                let payload = Data(#"{"result":{"content":{"type":"thread","channelId":"\#(channelId)","parentChannelId":"90"}}}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
            }
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: currentHost)
            }
            let clock = FakeClock()
            let resolver = DoorayDeepLinkResolver(configPath: statusFile.path)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: resolver,
                session: session, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            func fetch(_ id: String) async -> String? {
                await withCheckedContinuation { continuation in
                    enricher.fetchThreadChannels(channelIds: [id]) { snapshot in
                        continuation.resume(returning: snapshot?.threads.first?.channelId)
                    }
                }
            }

            try selectTenant(formerHost)
            let (results, completed) = AsyncStream<DoorayThreadChannelsSnapshot?>.makeStream()
            enricher.fetchThreadChannels(channelIds: ["31"]) { completed.yield($0); completed.finish() }
            var pending = DeferredWAPIResponse.formerTenant.stream.makeAsyncIterator()
            let late = try #require(await pending.next())
            try #require(late.transport.request.url?.lastPathComponent == "31")

            try selectTenant(currentHost)
            let (replacements, replacement) = AsyncStream<DoorayThreadChannelsSnapshot?>.makeStream()
            enricher.fetchThreadChannels(channelIds: ["31"]) { replacement.yield($0); replacement.finish() }
            _ = enricher.attemptedCountForTesting
            late.fail(.notConnectedToInternet)
            var newResult = replacements.makeAsyncIterator()
            #expect(await newResult.next()?.flatMap { $0.threads.first?.channelId } == "31")
            var oldResult = results.makeAsyncIterator()
            let failed = try #require(await oldResult.next())
            #expect(failed == nil)

            let immediate = await fetch("33")
            #expect(immediate == "33")
            #expect(requests.elements == ["31", "33"])

            clock.advance(by: 61)
            #expect(await fetch("34") == "34")
            #expect(requests.elements.last == "34")

            // Old responses are still obsolete until observed by a completion, even if no request
            // has been made with the new configuration.
            try selectTenant(formerHost)
            let (details, detail) = AsyncStream<DoorayThreadChannelsSnapshot?>.makeStream()
            let (pages, page) = AsyncStream<DoorayChannelLogsPage?>.makeStream()
            let (names, name) = AsyncStream<[String: String]>.makeStream()
            let (previews, preview) = AsyncStream<NotificationAttachment?>.makeStream()
            enricher.fetchThreadChannels(channelIds: ["31"]) { detail.yield($0); detail.finish() }
            let oldDetail = try #require(await pending.next())
            enricher.fetchRecentChannelLogs(channelId: "31", limit: 5) { page.yield($0); page.finish() }
            let oldPage = try #require(await pending.next())
            enricher.resolveMemberNames(memberIds: ["31"]) { name.yield($0); name.finish() }
            let oldNames = try #require(await pending.next())
            let notification = DoorayNotification(title: "Synthetic", subtitle: nil, body: "[스티커]", deliveredDate: clock.now(),
                                                  isTest: false, channelId: "31", channelSeq: 1, mediaKind: .sticker)
            enricher.enrich(notification: notification, channelId: "31") { _, result in
                preview.yield(result); preview.finish()
            }
            let mediaLogs = try #require(await pending.next())
            let sentAt = Int64(clock.now().timeIntervalSince1970 * 1000)
            mediaLogs.send(#"{"result":{"content":{"logs":[{"seq":1,"type":5,"sentAt":\#(sentAt),"text":"{\"stickerPackId\":16,\"stickerId\":\"01\"}"}]}}}"#)
            let media = try #require(await pending.next())
            try #require(media.transport.request.url?.path == "/messenger/v1/api/stickers/16/01")

            try #"{"currentTenantId":1,"tenantDomains":[]}"#.write(to: statusFile, atomically: true, encoding: .utf8)
            try #require(resolver.apiHost == nil)
            oldDetail.send(#"{"result":{"content":{"type":"thread","channelId":"31","parentChannelId":"90"}}}"#)
            oldPage.send(#"{"result":{"content":{"logs":[{"seq":1,"sentAt":1800000000000,"text":"Previous"}]}}}"#)
            oldNames.send(#"{"result":{"contents":[{"id":"31","name":"Previous"}]}}"#)
            media.send(try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC")))

            var detailResults = details.makeAsyncIterator()
            var pageResults = pages.makeAsyncIterator()
            var nameResults = names.makeAsyncIterator()
            var previewResults = previews.makeAsyncIterator()
            #expect(try #require(await detailResults.next()) == nil)
            #expect(try #require(await pageResults.next()) == nil)
            #expect(await nameResults.next() == [:])
            #expect(try #require(await previewResults.next()) == nil)
        }
    }

    @Test("Thread details cap active requests and complete pending batches on deinit")
    func threadDetailsBoundedAndCompleteOnDeinit() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'pending-detail-cookie', 100, 100);")
            }
            let host = "pending-details.dooray.com"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let releaseDetails = DispatchSemaphore(value: 0)
            StubURLProtocol.register(host: host) { _ in
                _ = releaseDetails.wait(timeout: .now() + 30)
                throw URLError(.cancelled)
            }
            defer {
                for _ in 0..<6 { releaseDetails.signal() }
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            var enricher: DoorayAttachmentEnricher? = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let snapshots = LockedArray<DoorayThreadChannelsSnapshot?>()
            enricher?.fetchThreadChannels(channelIds: ["31", "32", "33", "34", "35", "36"]) {
                snapshots.append($0)
            }
            _ = enricher?.attemptedCountForTesting
            #expect(scheduler.pendingCount == 4)
            enricher = nil
            #expect(snapshots.elements == [nil])
        }
    }

    private func withHeldFirstWAPIResponse(
        path: String,
        responseBody: @escaping @Sendable (Int) -> String,
        run: (DoorayAttachmentEnricher, AsyncStream<@Sendable () -> Void>, LockedBox<[String]>) async throws -> Void
    ) async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'test', 100, 100);")
            }
            let host = "held-\(UUID().uuidString.lowercased()).dooray.com"
            let (started, start) = AsyncStream<@Sendable () -> Void>.makeStream()
            let requests = LockedBox<[String]>([])
            // Holding startLoading blocks unrelated sessions on the URL loading queue.
            let handler: @Sendable (DeferredWAPIResponse.Response) -> Void = { response in
                let url = response.transport.request.url!
                let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
                let number = requests.withLock {
                    $0.append(pathAndQuery)
                    return $0.count
                }
                #expect(pathAndQuery == path)
                if number == 1 {
                    start.yield { response.send(responseBody(number)) }
                    start.finish()
                } else {
                    response.send(responseBody(number))
                }
            }
            DeferredWAPIResponse.held.withLock { $0[host] = handler }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DeferredWAPIResponse.self, StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                DeferredWAPIResponse.held.withLock { $0[host] = nil }
            }
            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            try await run(enricher, started, requests)
        }
    }

    @Test("Member lookups only coalesce within the same purge generation",
          .timeLimit(.minutes(1)), arguments: [Bool?.none, .some(false), .some(true)])
    func memberLookupAcrossPurge(critical: Bool?) async throws {
        let path = "/v2/wapi/members?ids=901"
        try await withHeldFirstWAPIResponse(path: path, responseBody: { number in
            #"{"result":{"contents":[{"id":"901","name":"\#(number == 1 ? "Original" : "Fresh")"}]}}"#
        }) { enricher, started, requests in
            func lookup() -> AsyncStream<[String: String]> {
                let (results, result) = AsyncStream<[String: String]>.makeStream()
                enricher.resolveMemberNames(memberIds: ["901"]) {
                    result.yield($0)
                    result.finish()
                }
                return results
            }
            var original = lookup().makeAsyncIterator()
            var transport = started.makeAsyncIterator()
            let first = try #require(await transport.next())

            if let critical { enricher.purgeCachesOnMemoryPressure(critical: critical) }
            var concurrent = lookup().makeAsyncIterator()
            _ = enricher.attemptedCountForTesting
            first()

            let expected = ["901": critical == nil ? "Original" : "Fresh"]
            let concurrentNames = await concurrent.next()
            let expectedRequests = critical == nil ? [path] : [path, path]
            #expect(concurrentNames == expected)
            #expect(requests.value == expectedRequests)
            if critical == nil {
                #expect(await original.next() == expected)
            } else {
                // Completion of the old lookup must not supply the fresh caller's result.
                _ = await original.next()
            }

            var subsequent = lookup().makeAsyncIterator()
            #expect(await subsequent.next() == expected)
            #expect(requests.value == expectedRequests)
        }
    }

    @Test("Cache purge leaves uncached thread-detail replies deliverable",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func threadDetailsAcrossCachePurge(critical: Bool) async throws {
        let path = "/messenger/v1/api/channel/25"
        try await withHeldFirstWAPIResponse(path: path, responseBody: { number in
            #"{"result":{"content":{"type":"thread","channelId":"25","parentChannelId":"\#(number == 1 ? "90" : "91")"}}}"#
        }) { enricher, started, requests in
            func fetchParent() -> AsyncStream<String?> {
                let (results, result) = AsyncStream<String?>.makeStream()
                enricher.fetchThreadChannels(channelIds: ["25"]) {
                    result.yield($0?.threads.first?.parentChannelId)
                    result.finish()
                }
                return results
            }
            var original = fetchParent().makeAsyncIterator()
            var transport = started.makeAsyncIterator()
            let first = try #require(await transport.next())

            enricher.purgeCachesOnMemoryPressure(critical: critical)
            var concurrent = fetchParent().makeAsyncIterator()
            _ = enricher.attemptedCountForTesting
            first()

            #expect(await original.next().flatMap { $0 } == "90")
            #expect(await concurrent.next().flatMap { $0 } == "90")
            #expect(requests.value == [path])

            var subsequent = fetchParent().makeAsyncIterator()
            #expect(await subsequent.next().flatMap { $0 } == "91")
            #expect(requests.value == [path, path])
        }
    }

    @Test("An ID that is not a member is looked up as an app, whose name is cached like a member's", arguments: [true, false])
    func appNamesResolve(exists: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "app-names-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 100, 100);")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                requests.append(url.path)
                let payload = switch url.path {
                case "/messenger/v1/api/apps/77" where exists: #"{"result":{"content":{"id":"77","name":"투표 앱"}}}"#
                case "/v2/wapi/members": #"{"result":{"contents":[{"id":"901","name":"홍길동"}]}}"#
                default: #"{"header":{"isSuccessful":false},"result":null}"#
                }
                return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)), Data(payload.utf8))
            }
            defer { StubURLProtocol.unregister(host: host); session.invalidateAndCancel() }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session, callbackQueue: nil
            )
            func names() async -> [String: String] {
                await withCheckedContinuation { continuation in
                    enricher.resolveMemberNames(memberIds: ["901", "77"]) { continuation.resume(returning: $0) }
                }
            }
            #expect(await names() == (exists ? ["901": "홍길동", "77": "투표 앱"] : ["901": "홍길동"]))
            #expect(await names()["77"] == (exists ? "투표 앱" : nil))
            #expect(requests.elements == ["/v2/wapi/members", "/messenger/v1/api/apps/77"])
        }
    }

    @Test("Cached member hits and misses expire by elapsed time despite wall-clock rollback",
          arguments: [false, true])
    func memberNameCacheFreshness(initialHit: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "member-freshness-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 100, 100);")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let wall = FakeClock()
            let elapsed = FakeClock()
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                if url.path.hasPrefix("/messenger/v1/api/apps/") {
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"result":null}"#.utf8))
                }
                requests.append(url.path)
                let hasFetchedOnce = requests.elements.count > 1
                let payload = if hasFetchedOnce {
                    #"{"result":{"contents":[{"id":"901","name":"Updated"}]}}"#
                } else if initialHit {
                    #"{"result":{"contents":[{"id":"901","name":"Original"}]}}"#
                } else {
                    #"{"result":{"contents":[]}}"#
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: wall, logCacheUptime: { elapsed.now().timeIntervalSinceReferenceDate },
                scheduler: FakeScheduler(clock: elapsed), callbackQueue: nil
            )
            func member() async -> String? {
                await withCheckedContinuation { continuation in
                    enricher.resolveMemberNames(memberIds: ["901"]) { continuation.resume(returning: $0["901"]) }
                }
            }

            let ttl: TimeInterval = initialHit ? 86_400 : 300
            let initialName: String? = initialHit ? "Original" : nil
            #expect(await member() == initialName)
            try #require(requests.elements == ["/v2/wapi/members"])
            wall.advance(by: -3_600)
            elapsed.advance(by: ttl - 1)
            #expect(await member() == initialName)
            #expect(requests.elements == ["/v2/wapi/members"])

            elapsed.advance(by: 1)
            #expect(await member() == "Updated")
            #expect(requests.elements == ["/v2/wapi/members", "/v2/wapi/members"])
        }
    }

    @Test("Changing the session on a shared host discards cached names and logs", .timeLimit(.minutes(1)))
    func sameHostAccountCacheOwnership() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "account-cache.example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture-a', 100, 100);")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let label = request.value(forHTTPHeaderField: "Cookie") == "SESSION=fixture-a" ? "Former" : "Current"
                requests.append(label)
                let payload = url.path == "/v2/wapi/members"
                    ? #"{"result":{"contents":[{"id":"901","name":"\#(label) member"}]}}"#
                    : #"{"result":{"content":{"logs":[{"seq":3,"sentAt":1800000000000,"text":"\#(label) message"}]}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
            }
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, logCacheUptime: { clock.now().timeIntervalSinceReferenceDate },
                scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            func member() async -> String? {
                await withCheckedContinuation { continuation in
                    enricher.resolveMemberNames(memberIds: ["901"]) { continuation.resume(returning: $0["901"]) }
                }
            }
            func message() async -> String? {
                await withCheckedContinuation { continuation in
                    enricher.fetchRecentChannelLogs(channelId: "901", limit: 5, bypassLogCache: false) {
                        continuation.resume(returning: $0?.entries.first?.text)
                    }
                }
            }
            try #require(await member() == "Former member")
            try #require(await message() == "Former message")
            #expect(await member() == "Former member")
            #expect(await message() == "Former message")
            #expect(requests.elements == ["Former", "Former"])

            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "UPDATE cookies SET last_access_utc = 200;")
            }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: cookieDB)
            #expect(await member() == "Former member")
            #expect(await message() == "Former message")
            #expect(requests.elements == ["Former", "Former"])

            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "UPDATE cookies SET value = 'fixture-b';")
            }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: cookieDB)
            #expect(await member() == "Current member")
            #expect(await message() == "Current message")
            #expect(requests.elements == ["Former", "Former", "Current", "Current"])
        }
    }

    @Test("Late names and channel logs cannot cross sessions before a replacement request", .timeLimit(.minutes(1)))
    func sameHostLateNamesAndLogs() async throws {
        try await withTempDirectoryAsync { dir in
            let host = DeferredWAPIResponse.sameHostLogsAndNames
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture-a', 100, 100);")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [DeferredWAPIResponse.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let (nameResults, names) = AsyncStream<[String: String]>.makeStream()
            let (logResults, logs) = AsyncStream<DoorayChannelLogsPage?>.makeStream()
            var requests = DeferredWAPIResponse.sameAccountLogsAndNames.stream.makeAsyncIterator()
            enricher.resolveMemberNames(memberIds: ["901"]) { names.yield($0); names.finish() }
            let oldNames = try #require(await requests.next())
            enricher.fetchRecentChannelLogs(channelId: "901", limit: 5) { logs.yield($0); logs.finish() }
            let oldLogs = try #require(await requests.next())

            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "UPDATE cookies SET value = 'fixture-b';")
            }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: cookieDB)
            oldNames.send(#"{"result":{"contents":[{"id":"901","name":"Former member"}]}}"#)
            oldLogs.send(#"{"result":{"content":{"logs":[{"seq":3,"sentAt":1800000000000,"text":"Former message"}]}}}"#)
            var receivedNames = nameResults.makeAsyncIterator()
            var receivedLogs = logResults.makeAsyncIterator()
            #expect(await receivedNames.next() == [:])
            #expect(try #require(await receivedLogs.next()) == nil)
        }
    }

    @Test("A held detail from a replaced same-host session cannot satisfy a new lookup", .timeLimit(.minutes(1)))
    func sameHostAccountHeldDetailOwnership() async throws {
        try await withTempDirectoryAsync { dir in
            let host = DeferredWAPIResponse.sameHostDetails
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture-a', 100, 100);")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [DeferredWAPIResponse.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            func fetch(onResult: @escaping @Sendable () -> Void = {}) -> AsyncStream<String?> {
                let (results, result) = AsyncStream<String?>.makeStream()
                enricher.fetchThreadChannels(channelIds: ["31"]) {
                    onResult()
                    result.yield($0?.threads.first?.parentChannelId)
                    result.finish()
                }
                return results
            }

            let finishedOld = LockedBox(false)
            var oldResults = fetch { finishedOld.withLock { $0 = true } }.makeAsyncIterator()
            var requests = DeferredWAPIResponse.sameAccountHost.stream.makeAsyncIterator()
            let old = try #require(await requests.next())
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "UPDATE cookies SET value = 'fixture-b';")
            }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: cookieDB)
            var currentResults = fetch().makeAsyncIterator()
            _ = enricher.attemptedCountForTesting
            if finishedOld.value {
                let current = try #require(await requests.next())
                #expect(current.transport.request.value(forHTTPHeaderField: "Cookie") == "SESSION=fixture-b")
                current.send(#"{"result":{"content":{"type":"thread","channelId":"31","parentChannelId":"91"}}}"#)
            } else {
                // Release the previous transport so the incorrect coalescing fails without waiting for timeouts.
                old.send(#"{"result":{"content":{"type":"thread","channelId":"31","parentChannelId":"90"}}}"#)
            }
            #expect(try #require(await oldResults.next()) == nil)
            #expect(try #require(await currentResults.next()) == "91")
        }
    }

    @Test("Obsolete tenants release all detail slots while the current tenant keeps its four-request bound",
          .timeLimit(.minutes(1)))
    func obsoleteTenantReleasesDetailSlots() async throws {
        try await withTempDirectoryAsync { dir in
            let formerHost = DeferredWAPIResponse.saturatedTenantHost
            let currentHost = "replacement-detail-tenant.example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            let config = dir.appendingPathComponent("config.json")
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                for host in [formerHost, currentHost] {
                    execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 100, 100);")
                }
            }
            func select(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#.write(to: config, atomically: true, encoding: .utf8)
            }
            try select(formerHost)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [DeferredWAPIResponse.self, StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            StubURLProtocol.register(host: currentHost) { request in
                let url = try #require(request.url)
                let payload = #"{"result":{"content":{"type":"thread","channelId":"\#(url.lastPathComponent)","parentChannelId":"91"}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
            }
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: currentHost)
            }
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: DoorayDeepLinkResolver(configPath: config.path),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let (oldResults, oldResult) = AsyncStream<DoorayThreadChannelsSnapshot?>.makeStream()
            enricher.fetchThreadChannels(channelIds: ["31", "32", "33", "34", "35"]) {
                oldResult.yield($0); oldResult.finish()
            }
            var requests = DeferredWAPIResponse.saturated.stream.makeAsyncIterator()
            var held: [DeferredWAPIResponse.Response] = []
            for _ in 0..<4 { held.append(try #require(await requests.next())) }
            try #require(scheduler.pendingCount == 4)

            try select(currentHost)
            let replacement = try #require(held.first?.transport.request.url?.lastPathComponent)
            let (newResults, newResult) = AsyncStream<DoorayThreadChannelsSnapshot?>.makeStream()
            enricher.fetchThreadChannels(channelIds: [replacement]) {
                newResult.yield($0); newResult.finish()
            }
            _ = enricher.attemptedCountForTesting
            let wasBlocked = scheduler.pendingCount == 4
            #expect(!wasBlocked, "Obsolete watchdogs must be cancelled before replacement admission")
            if wasBlocked {
                scheduler.advance(by: 6.5, drain: { _ = enricher.attemptedCountForTesting })
            }
            var old = oldResults.makeAsyncIterator()
            var current = newResults.makeAsyncIterator()
            #expect(try #require(await old.next()) == nil)
            #expect(try #require(await current.next())?.threads.first?.parentChannelId == "91")
        }
    }

    @Test("Switching API hosts isolates cached member names and channel logs with the same ID")
    func sameIDsAcrossTenantHosts() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            let configFile = dir.appendingPathComponent("config.json")
            let suffix = UUID().uuidString.lowercased()
            let hostA = "a-\(suffix).example.invalid"
            let hostB = "b-\(suffix).example.invalid"
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                for host in [hostA, hostB] {
                    execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 100, 100);")
                }
            }
            func selectHost(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#
                    .write(to: configFile, atomically: true, encoding: .utf8)
            }
            let requests = LockedArray<String>()
            for (host, label) in [(hostA, "Alpha"), (hostB, "Beta")] {
                StubURLProtocol.register(host: host) { request in
                    let url = try #require(request.url)
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    let payload: String
                    switch url.path {
                    case "/v2/wapi/members":
                        let query = try #require(url.query)
                        requests.append("\(label) \(query)")
                        let id = String(query.dropFirst("ids=".count))
                        payload = #"{"result":{"contents":[{"id":"\#(id)","name":"\#(label) member"}]}}"#
                    case "/messenger/v1/api/channel/901/logs", "/messenger/v1/api/channel/902/logs":
                        requests.append("\(label) \(url.deletingLastPathComponent().lastPathComponent)")
                        payload = #"{"result":{"content":{"logs":[{"seq":3,"sentAt":1800000000000,"text":"\#(label) message"}]}}}"#
                    case "/messenger/v1/api/channel/903/logs":
                        return (response, try Self.logsPage([Self.photoRow(3, in: "903")]))
                    case "/messenger/v2/api/channel/903/file/81":
                        return (response, label == "Alpha" ? Self.png : Self.gif)
                    default:
                        throw URLError(.unsupportedURL)
                    }
                    return (response, Data(payload.utf8))
                }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: hostA)
                StubURLProtocol.unregister(host: hostB)
            }
            let resolver = DoorayDeepLinkResolver(configPath: configFile.path)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: resolver, session: session,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            func member(_ id: String) async -> String? {
                await withCheckedContinuation { continuation in
                    enricher.resolveMemberNames(memberIds: [id]) { continuation.resume(returning: $0[id]) }
                }
            }
            func message(_ id: String) async -> String? {
                await withCheckedContinuation { continuation in
                    enricher.fetchRecentChannelLogs(channelId: id, limit: 5, bypassLogCache: false) {
                        continuation.resume(returning: $0?.entries.first?.text)
                    }
                }
            }

            func preview() async -> Data? {
                let notification = Self.photo(3, in: "903", at: Date(timeIntervalSince1970: 1_800_000_000))
                return await withCheckedContinuation { continuation in
                    enricher.enrich(notification: notification, channelId: "903") { _, result in
                        continuation.resume(returning: result?.previewData)
                    }
                }
            }

            try selectHost(hostA)
            try #require(resolver.apiHost == hostA)
            try #require(await member("901") == "Alpha member")
            try #require(await message("901") == "Alpha message")
            try #require(await preview() == Self.png)
            #expect(await member("901") == "Alpha member")
            #expect(await message("901") == "Alpha message")
            #expect(requests.elements == ["Alpha ids=901", "Alpha 901"])

            try selectHost(hostB)
            try #require(resolver.apiHost == hostB)
            let reusedMember = await member("901")
            let reusedMessage = await message("901")
            #expect(reusedMember == "Beta member")
            #expect(reusedMessage == "Beta message")
            #expect(await member("902") == "Beta member")
            #expect(await message("902") == "Beta message")
            #expect(await preview() == Self.gif)
            #expect(requests.elements == ["Alpha ids=901", "Alpha 901", "Beta ids=901", "Beta 901",
                                          "Beta ids=902", "Beta 902"])

            try #"{"currentTenantId":1,"tenantDomains":[]}"#.write(to: configFile, atomically: true, encoding: .utf8)
            try #require(resolver.apiHost == nil)
            #expect(await member("901") == nil)
            #expect(await message("901") == nil)
        }
    }

    private enum TenantPreviewPath: CaseIterable {
        case scoped, unscoped, queuedFormerResult
        case queuedWarningPressure, queuedCriticalPressure
    }

    @Test("Preview delivery respects tenant changes and critical memory pressure",
          .timeLimit(.minutes(1)), arguments: TenantPreviewPath.allCases)
    private func previewTenantOwnership(path: TenantPreviewPath) async throws {
        try await withTempDirectoryAsync { dir in
            let suffix = UUID().uuidString.lowercased()
            let formerHost = "former-\(suffix).example.invalid"
            let currentHost = "current-\(suffix).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            let status = dir.appendingPathComponent("config.json")
            let resolver = DoorayDeepLinkResolver(configPath: status.path)
            let channel = "903"
            let requests = LockedArray<String>()
            func select(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#.write(to: status, atomically: true, encoding: .utf8)
                try #require(resolver.apiHost == host)
            }
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(formerHost)', 'SESSION', 'fixture-a', 100, 100);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(currentHost)', 'SESSION', 'fixture-b', 100, 100);")
            }
            for host in [formerHost, currentHost] {
                StubURLProtocol.register(host: host) { request in
                    let url = try #require(request.url)
                    let former = host == formerHost
                    let expectedCookie = former ? "SESSION=fixture-a" : "SESSION=fixture-b"
                    try #require(request.value(forHTTPHeaderField: "Cookie") == expectedCookie)
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    if url.path == "/messenger/v2/api/channel/\(channel)/file/81" {
                        return (response, former ? Self.png : Self.gif)
                    }
                    try #require(url.path == "/messenger/v1/api/channel/\(channel)/logs")
                    requests.append(host)
                    return (response, try Self.logsPage([Self.photoRow(1, in: channel)]))
                }
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                for host in [formerHost, currentHost] { StubURLProtocol.unregister(host: host) }
            }
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: now)
            let callbacks = DispatchQueue(label: "preview-tenant-test")
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: resolver, session: session, clock: clock,
                scheduler: ImmediateEnrichmentRetry(scheduler: FakeScheduler(clock: clock)), callbackQueue: callbacks
            )
            func notification(host: String?) -> DoorayNotification {
                var item = Self.photo(1, in: channel, at: now)
                item.tenantHost = host
                return item
            }
            func loadPage() async -> DoorayChannelLogsPage? {
                await withCheckedContinuation { continuation in
                    enricher.fetchRecentChannelLogs(channelId: channel, limit: 10, bypassLogCache: false) {
                        continuation.resume(returning: $0)
                    }
                }
            }
            func preview(for item: DoorayNotification) async -> Data? {
                await withCheckedContinuation { continuation in
                    enricher.enrich(notification: item, channelId: channel) { id, attachment in
                        #expect(id == item.id)
                        continuation.resume(returning: attachment?.previewData)
                    }
                }
            }

            try select(formerHost)
            let retained = notification(host: resolver.apiHost)
            try #require(await loadPage()?.entries.first?.seq == 1)
            if [.queuedFormerResult, .queuedWarningPressure, .queuedCriticalPressure].contains(path) {
                // Finish the download while delivery is suspended.
                let results = LockedArray<Data?>()
                callbacks.suspend()
                enricher.enrich(notification: retained, channelId: channel) { id, attachment in
                    #expect(id == retained.id)
                    results.append(attachment?.previewData)
                }
                let deadline = Date().addingTimeInterval(30)
                while enricher.attemptedCountForTesting == 0 && Date() < deadline {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                let finished = enricher.attemptedCountForTesting == 1
                if path == .queuedFormerResult {
                    #expect(throws: Never.self) { try select(currentHost) }
                } else {
                    enricher.purgeCachesOnMemoryPressure(critical: path == .queuedCriticalPressure)
                }
                callbacks.resume()
                callbacks.sync {}
                try #require(finished)
                #expect(results.elements == [path == .queuedWarningPressure ? Self.png : nil])
                #expect(requests.elements == [formerHost, formerHost])
                if path != .queuedFormerResult {
                    let fresh: Data? = await withCheckedContinuation { continuation in
                        enricher.enrich(notification: retained, channelId: channel, bypassAttemptCache: true) { _, attachment in
                            continuation.resume(returning: attachment?.previewData)
                        }
                    }
                    #expect(fresh == Self.png)
                    #expect(requests.elements == [formerHost, formerHost, formerHost])
                }
                return
            }

            try select(currentHost)
            let before = requests.elements
            #expect(await preview(for: retained) == nil)
            #expect(requests.elements == before)

            let current = notification(host: path == .unscoped ? nil : resolver.apiHost)
            #expect(await preview(for: current) == Self.gif)
            #expect(requests.elements == [formerHost, currentHost])
        }
    }

    private func writeProfileSessionFixture(_ file: URL, host: String, fixture: String) {
        withTempSQLiteDB(at: file.path) { db in
            execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
            execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', '\(fixture)', 100, 100);")
        }
    }

    private static let notificationPreferencesPath = "/messenger/v1/api/member/preferences"

    private static func profileFixture(_ request: URLRequest, member: String) throws -> (HTTPURLResponse, Data) {
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let wire = ["id": member, "websocketUrl": "/socket", "accessToken": UUID().uuidString]
        return (response, try JSONSerialization.data(withJSONObject: ["result": ["content": wire]]))
    }

    @Test("Simulated channel read requires a confirmed profile even when same-host thread REST works",
          arguments: [false, true])
    func simulatedChannelReadRequiresProfile(confirmed: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "simulated-read-\(UUID().uuidString.lowercased()).example.invalid"
            let channel = "201"
            let db = dir.appendingPathComponent("Cookies")
            writeProfileSessionFixture(db, host: host, fixture: "fixture-session")
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                requests.append(url.path)
                let body: String
                switch url.path {
                case "/messenger/v1/api/members/me":
                    if confirmed { return try Self.profileFixture(request, member: "910") }
                    body = #"{"result":{"content":{}}}"#
                case "/messenger/v1/api/channel/\(channel)":
                    body = #"{"result":{"content":{"type":"thread","channelId":"201","parentChannelId":"90"}}}"#
                default:
                    Issue.record("Unexpected synthetic request")
                    throw URLError(.unsupportedURL)
                }
                return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)),
                        Data(body.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let resolver = StubDeepLinkResolver(apiHost: host)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: resolver, session: session,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let profile = await enricher.authorizeThreadSocket()
            try #require(profile?.memberId == (confirmed ? "910" : nil))
            let detail: DoorayThreadChannelsSnapshot? = await withCheckedContinuation { continuation in
                enricher.fetchThreadChannels(channelIds: [channel], expectedHost: host) { continuation.resume(returning: $0) }
            }
            try #require(detail?.threads.first?.channelId == channel)

            let directory = RoomDirectory(
                clock: clock, callbackQueue: nil, hostProvider: { resolver.apiHost },
                accountProvider: { enricher.observedAccount(forHost: $0) }
            )
            let generation = enricher.observedAccountGeneration
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, roomDirectory: directory
            )
            func add(_ seq: Int64, generation: UInt64?, test: Bool = false) -> UUID {
                var alert = DoorayNotification(
                    title: "Room", subtitle: nil, body: "Fixture \(seq)",
                    deliveredDate: clock.now(), isTest: test, channelId: channel, channelSeq: test ? nil : seq
                )
                alert.tenantHost = host
                alert.roomReadAccountGeneration = generation
                board.show(alert)
                return alert.id
            }
            func visible() -> Set<UUID> { Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) }
            let current = add(1, generation: generation)
            let unknown = add(2, generation: nil)
            let test = add(3, generation: nil, test: true)
            try #require(visible() == [current, unknown, test])

            let observation = directory.simulateRead()
            #expect(observation?.tenantHost == (confirmed ? host : nil))
            #expect(observation?.accountGeneration == (confirmed ? generation : nil))
            _ = board.markSimulatedChannelRead(channelId: channel, observation: observation)
            #expect(visible() == (confirmed ? [unknown] : [current, unknown]))
            #expect(requests.elements == ["/messenger/v1/api/members/me", "/messenger/v1/api/channel/\(channel)"])
        }
    }

    @Test("Rewriting the cookie file with the same session keeps the room directory; another session suspends it",
          arguments: [true, false])
    func cookieRewriteKeepsDirectory(sameSession: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "cookie-rewrite-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "first")
            writeProfileSessionFixture(replacement, host: host, fixture: sameSession ? "first" : "second")
            StubURLProtocol.register(host: host) { try Self.profileFixture($0, member: "910") }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let resolver = StubDeepLinkResolver(apiHost: host)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: resolver, session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            let clock = FakeClock()
            let directory = RoomDirectory(
                clock: clock, callbackQueue: nil,
                hostProvider: { resolver.apiHost }, accountProvider: { enricher.observedAccount(forHost: $0) }
            )
            let generation = enricher.observedAccountGeneration
            directory.recordServerRooms([ServerRoom(
                title: "서버 도구", updatedAt: clock.now(),
                receipt: RoomReadReceipt(channelId: "201", through: 1)
            )], tenantHost: host, accountGeneration: generation, update: .complete)
            let account = DoorayDeepLinkResolver.accountDiscriminator(host: host, memberId: "910")
            let scope = RoomRequestScope(host: host, accountGeneration: generation)
            let rooms = [RoomRuleOption(key: RoomRuleTarget.accountKey("201", accountDiscriminator: account), title: "서버 도구")]
            try #require(directory.ruleRooms == rooms)
            #expect(enricher.confirmedRoomAccountDiscriminator(for: scope) == account)
            #expect(enricher.confirmedRoomAccountDiscriminator(for: .init(host: host, accountGeneration: generation &+ 1)) == nil)

            try FileManager.default.removeItem(at: db)
            try FileManager.default.moveItem(at: replacement, to: db)
            // Messenger rewrites this file every few minutes; nothing else observes the session in between.
            for _ in 0..<2 {
                #expect(directory.ruleRooms == (sameSession ? rooms : []))
                #expect(enricher.confirmedRoomAccountDiscriminator(for: scope) == (sameSession ? account : nil))
                #expect(directory.isCurrentRoutingAccount(tenantHost: host, accountGeneration: generation) == sameSession)
            }
            #expect(enricher.confirmedMemberId(forHost: host) == "910")
            #expect(enricher.confirmedMemberId(forHost: "other.example.invalid") == nil)
        }
    }

    enum UnconfirmedSessionScenario: CaseIterable {
        case unprofiled, unchanged, sameMember, otherMember
        case passiveSameMember, passiveOtherMember
        case returnToProfiledTenant, returnToUnprofiledTenant
    }

    @Test("Room reads wait for the observed session's owner without requesting its profile",
          arguments: UnconfirmedSessionScenario.allCases)
    func roomReadsAcrossUnconfirmedSession(scenario: UnconfirmedSessionScenario) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "room-read-session-\(UUID().uuidString.lowercased()).example.invalid"
            let configFile = dir.appendingPathComponent("config.json")
            func select(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#
                    .write(to: configFile, atomically: true, encoding: .utf8)
            }
            try select(host)
            let resolver = DoorayDeepLinkResolver(configPath: configFile.path)
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "first")
            writeProfileSessionFixture(replacement, host: host, fixture: "second")
            let member = LockedBox("910")
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                requests.append(request.url?.path ?? "")
                return try Self.profileFixture(request, member: member.value)
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: resolver, session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            if scenario != .unprofiled && scenario != .returnToUnprofiledTenant {
                try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            }
            let oldSession = enricher.authenticatedSessionGeneration
            let oldGeneration = enricher.observedAccountGeneration
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore()
            let directory = RoomDirectory(
                clock: clock, callbackQueue: nil, hostProvider: { resolver.apiHost },
                accountProvider: { enricher.observedAccount(forHost: $0) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings,
                scheduler: scheduler, roomDirectory: directory
            )
            let receipts = LockedArray<UInt64>()
            directory.onRoomsRead = { read, host, generation, replacesDirectory in
                receipts.append(generation)
                engine.markRoomsRead(read, tenantHost: host, accountGeneration: generation, replacesDirectory: replacesDirectory)
            }
            func addAlert(_ id: Int64, generation: UInt64) -> UUID {
                var alert = DoorayNotification(
                    title: "Room", subtitle: nil, body: "Alert \(id)",
                    deliveredDate: clock.now(), isTest: false, channelId: "201", channelSeq: id
                )
                alert.tenantHost = host
                alert.roomReadAccountGeneration = generation
                engine.show(alert)
                return alert.id
            }
            /// The server's answer for the room, owned by the account observed when it arrives.
            func read(through seq: Int64) {
                directory.recordServerRooms(
                    [ServerRoom(title: "Room", updatedAt: clock.now(), receipt: RoomReadReceipt(channelId: "201", through: seq))],
                    tenantHost: resolver.apiHost, accountGeneration: enricher.observedAccountGeneration
                )
            }
            func visibleAlerts() -> [UUID] {
                engine.snapshot.cards.flatMap(\.messages).map(\.id)
            }

            if scenario == .returnToProfiledTenant || scenario == .returnToUnprofiledTenant {
                let otherHost = "other-\(host)"
                let otherDB = dir.appendingPathComponent("Other")
                writeProfileSessionFixture(otherDB, host: otherHost, fixture: "other")
                StubURLProtocol.register(host: otherHost) { request in
                    requests.append(request.url?.path ?? "")
                    return try Self.profileFixture(request, member: "920")
                }
                defer { StubURLProtocol.unregister(host: otherHost) }

                try select(otherHost)
                try FileManager.default.removeItem(at: db)
                try FileManager.default.moveItem(at: otherDB, to: db)
                try #require(await enricher.authorizeThreadSocket()?.memberId == "920")

                try select(host)
                try FileManager.default.removeItem(at: db)
                try FileManager.default.moveItem(at: replacement, to: db)
                let returningGeneration = enricher.observedAccountGeneration
                let returningAlert = addAlert(1, generation: returningGeneration)
                read(through: 1)

                let profilePath = "/messenger/v1/api/members/me"
                let beforeConfirmation = scenario == .returnToUnprofiledTenant ? 1 : 2
                #expect(requests.elements == Array(repeating: profilePath, count: beforeConfirmation))
                #expect(receipts.elements.isEmpty)
                #expect(visibleAlerts() == [returningAlert])

                try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
                #expect(receipts.elements.isEmpty)
                #expect(visibleAlerts() == [returningAlert])

                let confirmedGeneration = enricher.observedAccountGeneration
                let confirmedAlert = addAlert(2, generation: confirmedGeneration)
                #expect(visibleAlerts().contains(confirmedAlert))
                read(through: 2)
                #expect(receipts.elements == [confirmedGeneration])
                #expect(visibleAlerts() == [returningAlert])
                #expect(requests.elements == Array(repeating: profilePath, count: beforeConfirmation + 1))
                return
            }

            let oldAlert = addAlert(1, generation: oldGeneration)
            if scenario != .unchanged {
                try FileManager.default.removeItem(at: db)
                try FileManager.default.moveItem(at: replacement, to: db)
                // A room read can arrive before any active session observer runs.
                if scenario != .passiveSameMember && scenario != .passiveOtherMember {
                    #expect(enricher.authenticatedSessionGeneration != oldSession)
                }
                if scenario == .unprofiled {
                    #expect(enricher.observedAccountGeneration > oldGeneration)
                    read(through: 1)
                    #expect(visibleAlerts() == [oldAlert])
                    #expect(requests.elements.isEmpty)
                    return
                }
                #expect(enricher.observedAccountGeneration == oldGeneration)
            }
            read(through: 1)
            if scenario == .unchanged {
                #expect(receipts.elements == [oldGeneration])
                #expect(visibleAlerts().isEmpty)
                #expect(requests.elements == ["/messenger/v1/api/members/me"])
                return
            }
            #expect(receipts.elements.isEmpty)
            #expect(visibleAlerts() == [oldAlert])
            let changesMember = scenario == .otherMember || scenario == .passiveOtherMember
            #expect(requests.elements == ["/messenger/v1/api/members/me"])
            if changesMember { member.value = "920" }
            try #require(await enricher.authorizeThreadSocket()?.memberId == member.value)
            let generation = enricher.observedAccountGeneration
            #expect(receipts.elements.isEmpty)
            #expect(visibleAlerts() == [oldAlert])

            let newAlert = addAlert(2, generation: generation)
            #expect(visibleAlerts().contains(newAlert))
            read(through: 2)
            #expect(receipts.elements == [generation])
            #expect(visibleAlerts() == (changesMember ? [oldAlert] : []))
            #expect(requests.elements == Array(repeating: "/messenger/v1/api/members/me", count: 2))
        }
    }

    enum RoomAuthorizationScenario: CaseIterable {
        case stableProfile, rotationWithoutProfile, rotationWithProfile
    }

    @Test("An auth rejection cannot retry a profile-owned room path under an unconfirmed replacement",
          arguments: RoomAuthorizationScenario.allCases)
    func roomAuthorizationRetry(scenario: RoomAuthorizationScenario) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "room-authorization-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "first")
            writeProfileSessionFixture(replacement, host: host, fixture: "second")
            let requests = LockedArray<String>()
            let roomPath = "/messenger/v1/api/channel/101"
            let profilePath = "/messenger/v1/api/members/me"
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let firstRoomRequest = !requests.elements.contains(roomPath)
                requests.append(url.path)
                if url.path == profilePath {
                    return try Self.profileFixture(request, member: "910")
                }
                let reject = firstRoomRequest && scenario != .stableProfile
                if reject {
                    // The room request has already started under the original session.
                    try FileManager.default.removeItem(at: db)
                    try FileManager.default.moveItem(at: replacement, to: db)
                }
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: reject ? 401 : 200, httpVersion: nil, headerFields: nil
                ))
                let room = #"{"result":{"content":{"channelId":"101","type":"private","title":"Room","seq":2,"readSeq":2,"unreadCount":0}}}"#
                return (response, reject ? Data() : Data(room.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            if scenario != .rotationWithoutProfile {
                try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            }
            let rooms: [DoorayRoomSummary]? = await withCheckedContinuation { done in
                enricher.fetchRooms(channelId: "101", expectedHost: host) { done.resume(returning: $0) }
            }
            switch scenario {
            case .stableProfile:
                #expect(rooms?.map(\.channelId) == ["101"])
                #expect(requests.elements == [profilePath, roomPath])
            case .rotationWithoutProfile:
                #expect(rooms == nil)
                #expect(requests.elements == [roomPath, roomPath])
            case .rotationWithProfile:
                #expect(rooms == nil)
                #expect(requests.elements == [profilePath, roomPath])
            }
        }
    }

    @Test("Requests for the same room log are shared only within one connection of one account", .timeLimit(.minutes(1)))
    func roomLogRequestsAreScoped() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "room-scope-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies")
            writeProfileSessionFixture(db, host: host, fixture: "first")
            let (transports, transport) = AsyncStream<DeferredWAPIResponse.Response>.makeStream()
            let handler: @Sendable (DeferredWAPIResponse.Response) -> Void = { response in
                if response.transport.request.url?.lastPathComponent == "me" {
                    do { response.send(try Self.profileFixture(response.transport.request, member: "910").1) }
                    catch { response.fail(.cannotParseResponse) }
                } else {
                    transport.yield(response)
                }
            }
            DeferredWAPIResponse.held.withLock { $0[host] = handler }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [DeferredWAPIResponse.self, StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            defer {
                session.invalidateAndCancel()
                DeferredWAPIResponse.held.withLock { $0[host] = nil }
                transport.finish()
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            let account = try #require(enricher.confirmedRoomAccountGeneration(forHost: host))
            let current = RoomRequestScope(host: host, accountGeneration: account, logConnectionID: UUID())
            let reconnected = RoomRequestScope(host: host, accountGeneration: account, logConnectionID: UUID())

            let (results, result) = AsyncStream<String>.makeStream()
            func fetch(_ name: String, _ scope: RoomRequestScope?) {
                let completion: @Sendable (DoorayChannelLogsPage?) -> Void = { result.yield("\(name) \($0?.entries.first?.text ?? "-")") }
                if let scope {
                    enricher.fetchRecentChannelLogs(channelId: "102", limit: 100, roomScope: scope, completion: completion)
                } else {
                    enricher.fetchRecentChannelLogs(channelId: "102", limit: 100, completion: completion)
                }
            }
            var requests = transports.makeAsyncIterator()
            fetch("first", current)
            let shared = try #require(await requests.next())
            fetch("second", current)
            fetch("reconnected", reconnected)
            let fresh = try #require(await requests.next())
            fetch("unscoped", nil)
            let unscoped = try #require(await requests.next())
            func answer(_ response: DeferredWAPIResponse.Response, _ text: String) {
                response.send(#"{"result":{"content":{"hasPrev":false,"logs":[{"seq":1,"sentAt":1800000000000,"text":"\#(text)"}]}}}"#)
            }
            answer(shared, "A")
            answer(fresh, "B")
            answer(unscoped, "C")
            var received: Set<String> = []
            var next = results.makeAsyncIterator()
            for _ in 0..<4 { received.insert(try #require(await next.next())) }
            #expect(received == ["first A", "second A", "reconnected B", "unscoped C"])

            fetch("stale", RoomRequestScope(host: host, accountGeneration: account &+ 1, logConnectionID: UUID()))
            #expect(await next.next() == "stale -")
        }
    }

    enum RoomFollowupRotation: CaseIterable {
        case stable, accountBeforeDispatch, hostBeforeDispatch, accountBeforeRetry
    }

    @Test("Room follow-up requests retain the outgoing room's account and host",
          .timeLimit(.minutes(1)), arguments: RoomFollowupRotation.allCases)
    func roomFollowupOwnership(rotation: RoomFollowupRotation) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "room-followup-\(UUID().uuidString.lowercased()).example.invalid"
            let otherHost = "other-\(host)"
            let configFile = dir.appendingPathComponent("config.json")
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            let resolver = DoorayDeepLinkResolver(configPath: configFile.path)
            @Sendable func setHost(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#
                    .write(to: configFile, atomically: true, encoding: .utf8)
            }
            @Sendable func rotate() throws {
                _ = try FileManager.default.replaceItemAt(db, withItemAt: replacement)
                if rotation == .hostBeforeDispatch { try setHost(otherHost) }
            }
            try setHost(host)
            writeProfileSessionFixture(db, host: host, fixture: "first")
            writeProfileSessionFixture(replacement, host: rotation == .hostBeforeDispatch ? otherHost : host, fixture: "second")
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let requests = LockedArray<String>()
            let rotateOnNextAccountCheck = LockedBox(false)
            let profile = "/messenger/v1/api/members/me"
            let directory = "/messenger/v1/api/channels"
            let lookup = "/v2/wapi/members"
            for registeredHost in [host, otherHost] {
                StubURLProtocol.register(host: registeredHost) { request in
                    let url = try #require(request.url)
                    // Notification settings are fetched beside the directory and are not a room follow-up.
                    if url.path == Self.notificationPreferencesPath {
                        return (try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)), Data())
                    }
                    let alreadySent = requests.elements.contains("\(host)\(lookup)")
                    requests.append("\(registeredHost)\(url.path)")
                    if url.path == profile { return try Self.profileFixture(request, member: "910") }
                    if url.path == directory, rotation == .accountBeforeDispatch || rotation == .hostBeforeDispatch {
                        rotateOnNextAccountCheck.value = true
                    }
                    let reject = url.path == lookup && rotation == .accountBeforeRetry && !alreadySent
                    if reject { try rotate() }
                    let body: String
                    switch url.path {
                    case directory:
                        body = #"{"result":{"contents":[{"channelId":"101","type":"direct","opponentId":"812","seq":2,"readSeq":2,"unreadCount":0}]}}"#
                    case lookup:
                        #expect(url.query == "ids=812")
                        body = #"{"result":{"contents":[{"id":"812","name":"Sender"}]}}"#
                    default:
                        Issue.record("Unexpected room request path")
                        body = ""
                    }
                    let response = try #require(HTTPURLResponse(
                        url: url, statusCode: reject ? 401 : 200, httpVersion: nil, headerFields: nil
                    ))
                    return (response, reject ? Data() : Data(body.utf8))
                }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            defer {
                session.invalidateAndCancel()
                for registeredHost in [host, otherHost] { StubURLProtocol.unregister(host: registeredHost) }
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: resolver, session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            let generation = try #require(enricher.confirmedRoomAccountGeneration(forHost: host))
            let updates = AsyncStream<[ServerRoom]>.makeStream()
            let sync = RoomReadSynchronizer(
                fetcher: enricher, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil,
                accountGenerationProvider: { _ in
                    // Freeze the socket's last confirmed answer. Rotate between that answer
                    // and the adapter's queue checking the credentials for the follow-up.
                    if rotateOnNextAccountCheck.withLock({ pending in
                        defer { pending = false }
                        return pending
                    }) {
                        #expect(throws: Never.self) { try rotate() }
                    }
                    return generation
                }
            ) { rooms, _, _, _, _, published in
                updates.continuation.yield(rooms)
                published(true)
            }
            var results = updates.stream.makeAsyncIterator()
            sync.handle(.connected, tenantHost: host, connectedAccountGeneration: generation)
            let room = try #require(await results.next()?.first)
            #expect(room.title == (rotation == .stable ? "Sender" : nil))
            var expected = [profile, directory]
            if rotation == .stable || rotation == .accountBeforeRetry { expected.append(lookup) }
            #expect(requests.elements == expected.map { "\(host)\($0)" })
            // Submit the settings request before the session is invalidated.
            sync.flushForTesting()
            _ = enricher.attemptedCountForTesting
        }
    }

    @Test("Room requests and activation wait for the replacement session's profile", arguments: [false, true])
    func roomFetchAcrossUnconfirmedSession(changesMember: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "room-session-\(UUID().uuidString.lowercased()).example.invalid"
            let configFile = dir.appendingPathComponent("config.json")
            try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#
                .write(to: configFile, atomically: true, encoding: .utf8)
            let resolver = DoorayDeepLinkResolver(configPath: configFile.path)
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "first")
            writeProfileSessionFixture(replacement, host: host, fixture: "second")
            let profile = LockedBox("910")
            let roomPaths = LockedArray<String>()
            let profileRequests = LockedBox(0)
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                if url.lastPathComponent == "me" {
                    profileRequests.withLock { $0 += 1 }
                    return try Self.profileFixture(request, member: profile.value)
                }
                roomPaths.append(url.path)
                let body = #"{"result":{"content":{"channelId":"101","type":"private","title":"Room","seq":2,"readSeq":2,"unreadCount":0}}}"#
                let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (response, Data(body.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: resolver, session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            func room(expectedGeneration: UInt64? = nil) async -> [DoorayRoomSummary]? {
                await withCheckedContinuation { done in
                    enricher.fetchRooms(channelId: "101", expectedHost: host, expectedAccountGeneration: expectedGeneration) {
                        done.resume(returning: $0)
                    }
                }
            }

            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            let oldGeneration = try #require(enricher.confirmedRoomAccountGeneration(forHost: host, memberId: "910"))
            #expect(await room(expectedGeneration: oldGeneration)?.map(\.channelId) == ["101"])

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .priorityAll, doorayMemberId: "910", useDeepLinkOnCardClick: true
            ))
            let callbacks = DispatchQueue(label: "test.room-read-callback")
            let resume = DispatchSemaphore(value: 0)
            let directory = RoomDirectory(
                clock: clock, callbackQueue: callbacks,
                hostProvider: { resolver.apiHost }, accountProvider: { enricher.observedAccount(forHost: $0) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver, roomDirectory: directory,
                activationAccountGeneration: { enricher.confirmedRoomAccountGeneration(forHost: $0) }
            )
            let receipts = LockedArray<RoomReadReceipt>()
            directory.onRoomsRead = { read, _, _, _ in receipts.append(contentsOf: read) }
            var notification = DoorayNotification(
                title: "Room", subtitle: "Sender", body: "New alert", sender: "Sender",
                deliveredDate: clock.now(), isTest: false, channelId: "101"
            )
            notification.tenantHost = host
            notification.roomReadAccountGeneration = oldGeneration
            notification.channelSeq = 3
            engine.show(notification)
            let cardId = try #require(engine.snapshot.cards.first?.id)
            let url = try #require(resolver.buildChannelURL(channelId: "101", memberId: "910"))
            let openRoom: [BoardEffect] = [.executeActivation(.openDeepLink(url))]
            let openMessenger: [BoardEffect] = [.executeActivation(.activateMessenger)]
            try #require(engine.activateCard(cardId: cardId) == openRoom)

            // Hold delivery of an accepted receipt until the session changes but the
            // passive account generation still identifies the old socket's member.
            callbacks.async { _ = resume.wait(timeout: .now() + 30) }
            let serverRoom = ServerRoom(
                title: "Verified room", updatedAt: clock.now(),
                receipt: RoomReadReceipt(channelId: "101", through: 2)
            )
            let checked = LockedArray<Bool>()
            let isAccountCurrent: @Sendable () -> Bool = {
                enricher.confirmedRoomAccountGeneration(forHost: host) == oldGeneration
            }
            directory.recordServerRooms([serverRoom], tenantHost: host, accountGeneration: oldGeneration,
                                        isCurrent: isAccountCurrent) { checked.append($0) }
            #expect(checked.elements.isEmpty)
            try FileManager.default.removeItem(at: db)
            try FileManager.default.moveItem(at: replacement, to: db)
            #expect(engine.activateCard(cardId: cardId) == openMessenger)
            #expect(engine.snapshot.cards.first?.id == cardId)
            resume.signal()
            callbacks.sync {}
            #expect(receipts.elements.isEmpty)
            #expect(checked.elements == [false])

            let blocked = ServerRoom(title: "Unverified", updatedAt: clock.now(), receipt: serverRoom.receipt)
            directory.recordServerRooms([blocked], tenantHost: host, accountGeneration: oldGeneration,
                                        isCurrent: isAccountCurrent) { checked.append($0) }
            #expect(checked.elements == [false, false])

            #expect(enricher.confirmedRoomAccountGeneration(forHost: host) == nil)
            #expect(await room() == nil)
            #expect(roomPaths.elements == ["/messenger/v1/api/channel/101"])
            #expect(profileRequests.value == 1)
            #expect(enricher.observedAccountGeneration == oldGeneration)

            let member = changesMember ? "920" : "910"
            profile.value = member
            try #require(await enricher.authorizeThreadSocket()?.memberId == member)
            let newGeneration = try #require(enricher.confirmedRoomAccountGeneration(forHost: host, memberId: member))
            #expect((newGeneration != oldGeneration) == changesMember)
            #expect(engine.activateCard(cardId: cardId) == (changesMember ? openMessenger : openRoom))
            if changesMember { #expect(await room(expectedGeneration: oldGeneration) == nil) }
            #expect(await room(expectedGeneration: newGeneration)?.map(\.channelId) == ["101"])
            #expect(roomPaths.elements == Array(repeating: "/messenger/v1/api/channel/101", count: 2))
            #expect(profileRequests.value == 2)

            _ = engine.snoozeCard(cardId: cardId, duration: 60)
            #expect(engine.snapshot.cards.isEmpty)
        }
    }

    @Test("Queued preview enrichment requires the replacement session's observed profile",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func queuedAttachmentAcrossUnconfirmedSession(changesMember: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "queued-attachment-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "first")
            writeProfileSessionFixture(replacement, host: host, fixture: "second")
            let member = changesMember ? "920" : "910"
            let profile = LockedBox("910")
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                requests.append(url.path)
                if url.lastPathComponent == "me" {
                    return try Self.profileFixture(request, member: profile.value)
                }
                let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                if url.lastPathComponent != "logs" { return (response, Self.png) }
                return (response, try Self.logsPage([Self.photoRow(1, in: url.deletingLastPathComponent().lastPathComponent)]))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: now)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: ImmediateEnrichmentRetry(scheduler: FakeScheduler(clock: clock)),
                callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            let oldGeneration = try #require(enricher.confirmedRoomAccountGeneration(forHost: host))
            func notification(generation: UInt64) -> DoorayNotification {
                var item = Self.photo(1, in: "903", at: now)
                item.tenantHost = host
                item.roomReadAccountGeneration = generation
                return item
            }
            let retained = notification(generation: oldGeneration)
            let pending: Data? = await withCheckedContinuation { done in
                enricher.fetchRecentChannelLogs(channelId: "904", limit: 5, bypassLogCache: true) { page in
                    #expect(page != nil)
                    // Both callbacks use the enrichment queue; the new work can't start until this returns.
                    enricher.enrich(notification: retained, channelId: "903") { id, attachment in
                        #expect(id == retained.id)
                        done.resume(returning: attachment?.previewData)
                    }
                    #expect(throws: Never.self) {
                        try FileManager.default.replaceItemAt(db, withItemAt: replacement)
                    }
                }
            }
            let profilePath = "/messenger/v1/api/members/me"
            let expected = [profilePath, "/messenger/v1/api/channel/904/logs"]
            #expect(pending == nil)
            #expect(requests.elements == expected)
            #expect(enricher.observedAccountGeneration == oldGeneration)

            func preview(for item: DoorayNotification) async -> Data? {
                await withCheckedContinuation { done in
                    enricher.enrich(notification: item, channelId: "903") { _, attachment in
                        done.resume(returning: attachment?.previewData)
                    }
                }
            }
            profile.value = member
            try #require(await enricher.authorizeThreadSocket()?.memberId == member)
            let newGeneration = try #require(enricher.confirmedRoomAccountGeneration(forHost: host))
            #expect((newGeneration != oldGeneration) == changesMember)
            if changesMember {
                #expect(await preview(for: retained) == nil)
                #expect(requests.elements == expected + [profilePath])
                #expect(await preview(for: notification(generation: newGeneration)) == Self.png)
            } else {
                #expect(await preview(for: retained) == Self.png)
            }
            #expect(requests.elements == expected + [
                profilePath, "/messenger/v1/api/channel/903/logs", "/messenger/v2/api/channel/903/file/81",
            ])
        }
    }

    private struct ObserveAttachmentTimers: SchedulerPort {
        let scheduler: FakeScheduler
        let onSchedule: @Sendable (TimeInterval) -> Void

        func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            let token = scheduler.scheduleOnce(after: delay, action: action)
            onSchedule(delay)
            return token
        }

        func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            scheduler.scheduleRepeating(interval: interval, action: action)
        }
    }

    private enum AttachmentProfileRetryEvent: Equatable {
        case waiting, prematureRequest, finished(Data?)
    }

    @Test("A preview retry sends the room path only after confirming the same account",
          .timeLimit(.minutes(1)), arguments: ["910", nil, "920"] as [String?])
    func attachmentRetryDuringConfirmedProfileChange(member: String?) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "attachment-profile-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "fixture-first")
            writeProfileSessionFixture(replacement, host: host, fixture: "fixture-replacement")
            let requests = LockedArray<String>()
            let profilePath = "/messenger/v1/api/members/me"
            let logPath = "/messenger/v1/api/channel/903/logs"
            let filePath = "/messenger/v2/api/channel/903/file/81"
            let profile = LockedBox("910")
            let (events, event) = AsyncStream<AttachmentProfileRetryEvent>.makeStream()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let preceding = requests.elements
                requests.append(url.path)
                if url.path == profilePath {
                    let expected = preceding.isEmpty ? "SESSION=fixture-first" : "SESSION=fixture-replacement"
                    #expect(request.value(forHTTPHeaderField: "Cookie") == expected)
                    return try Self.profileFixture(request, member: profile.value)
                }
                if url.path == filePath {
                    #expect(request.value(forHTTPHeaderField: "Cookie") == "SESSION=fixture-replacement")
                    return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)), Self.png)
                }
                try #require(url.path == logPath)
                let rejected = preceding == [profilePath]
                let expected = rejected ? "SESSION=fixture-first" : "SESSION=fixture-replacement"
                #expect(request.value(forHTTPHeaderField: "Cookie") == expected)
                if rejected {
                    try FileManager.default.removeItem(at: db)
                    try FileManager.default.moveItem(at: replacement, to: db)
                } else if preceding != [profilePath, logPath, profilePath] {
                    event.yield(.prematureRequest)
                }
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: rejected ? 401 : 200, httpVersion: nil, headerFields: nil
                ))
                return (response, rejected ? Data() : try Self.logsPage([Self.photoRow(1, in: "903")]))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                StubURLProtocol.unregister(host: host)
                session.invalidateAndCancel()
            }
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: ObserveAttachmentTimers(scheduler: scheduler) { delay in
                    if delay == 7 { event.yield(.waiting) }
                }, callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            var notification = Self.photo(1, in: "903", at: clock.now())
            notification.tenantHost = host
            let completionCount = LockedBox(0)
            enricher.enrich(notification: notification, channelId: "903") { _, attachment in
                completionCount.withLock { $0 += 1 }
                event.yield(.finished(attachment?.previewData))
                event.finish()
            }
            var observed = events.makeAsyncIterator()
            try #require(await observed.next() == .waiting)
            #expect(requests.elements == [profilePath, logPath])
            #expect(completionCount.value == 0)

            if let member {
                profile.value = member
                try #require(await enricher.authorizeThreadSocket()?.memberId == member)
            } else {
                scheduler.advance(by: 7, drain: { _ = enricher.attemptedCountForTesting })
            }
            #expect(await observed.next() == .finished(member == "910" ? Self.png : nil))
            #expect(await observed.next() == nil)
            if member == nil {
                #expect(requests.elements == [profilePath, logPath])
                // A late confirmation must not send another lookup or deliver another result.
                try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            }
            scheduler.advance(by: 7, drain: { _ = enricher.attemptedCountForTesting })
            let expected = [profilePath, logPath, profilePath] + (member == "910" ? [logPath, filePath] : [])
            #expect(requests.elements == expected)
            #expect(completionCount.value == 1)
        }
    }

    @Test("A preview download does not retry with an unconfirmed session")
    func previewRetryDoesNotCrossProfiles() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "preview-profile-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            writeProfileSessionFixture(db, host: host, fixture: "fixture-first")
            writeProfileSessionFixture(replacement, host: host, fixture: "fixture-replacement")
            let profilePath = "/messenger/v1/api/members/me"
            let logPath = "/messenger/v1/api/channel/12/logs"
            let previewPath = "/messenger/v2/api/channel/12/file/81"
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let preceding = requests.elements
                requests.append(url.path)
                if url.path == profilePath { return try Self.profileFixture(request, member: "910") }
                switch url.path {
                case logPath:
                    let payload = #"{"result":{"content":{"logs":[{"id":"71","seq":1,"channelId":"12","type":4,"sentAt":1800000000000,"senderName":"Alice","file":{"id":"81","fileName":"photo.png","mimeType":"image/png"}}]}}}"#
                    return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)),
                            Data(payload.utf8))
                case previewPath:
                    let rejected = !preceding.contains(previewPath)
                    let expected = rejected ? "SESSION=fixture-first" : "SESSION=fixture-replacement"
                    #expect(request.value(forHTTPHeaderField: "Cookie") == expected)
                    if rejected {
                        try FileManager.default.removeItem(at: db)
                        try FileManager.default.moveItem(at: replacement, to: db)
                    }
                    return (try #require(HTTPURLResponse(
                        url: url, statusCode: rejected ? 401 : 200, httpVersion: nil, headerFields: nil
                    )), Data())
                default:
                    throw URLError(.resourceUnavailable)
                }
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                StubURLProtocol.unregister(host: host)
                session.invalidateAndCancel()
            }
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let startedRequests = LockedBox(0)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: db.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: ObserveAttachmentTimers(scheduler: FakeScheduler(clock: clock)) { delay in
                    if delay == 6.5 { startedRequests.withLock { $0 += 1 } }
                }, callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket()?.memberId == "910")
            var notification = Self.photo(1, in: "12", at: clock.now())
            notification.tenantHost = host
            let preview: NotificationAttachment? = await withCheckedContinuation { done in
                enricher.enrich(notification: notification, channelId: "12") { _, attachment in
                    done.resume(returning: attachment)
                }
            }
            // Drain past the rejected attempt's completion even if its retry has not yet reached URLProtocol.
            _ = enricher.attemptedCountForTesting
            #expect(preview == nil)
            #expect(startedRequests.value == 3)
            #expect(requests.elements == [profilePath, logPath, previewPath])
        }
    }

    @Test("A scoped notification can retry after its tenant refreshes the session",
          .timeLimit(.minutes(1)))
    func scopedAttachmentAuthRetry() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "attachment-auth-\(UUID().uuidString.lowercased()).example.invalid"
            let database = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("replacement.sqlite")
            for (file, value) in [(database, "fixture-a"), (replacement, "fixture-b")] {
                withTempSQLiteDB(at: file.path) { db in
                    execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                    execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', '\(value)', 100, 100);")
                }
            }
            let requests = LockedBox(0)
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                if url.path == "/messenger/v2/api/channel/903/file/81" {
                    try #require(request.value(forHTTPHeaderField: "Cookie") == "SESSION=fixture-b")
                    return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)), Self.png)
                }
                try #require(url.path == "/messenger/v1/api/channel/903/logs")
                let isFirst = requests.withLock { $0 += 1; return $0 == 1 }
                let expected = isFirst ? "SESSION=fixture-a" : "SESSION=fixture-b"
                try #require(request.value(forHTTPHeaderField: "Cookie") == expected)
                if isFirst {
                    try FileManager.default.removeItem(at: database)
                    try FileManager.default.moveItem(at: replacement, to: database)
                }
                let response = try #require(HTTPURLResponse(url: url, statusCode: isFirst ? 401 : 200,
                                                            httpVersion: nil, headerFields: nil))
                return (response, isFirst ? Data() : try Self.logsPage([Self.photoRow(1, in: "903")]))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(initialDate: now)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: database.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host), session: session,
                clock: clock, scheduler: ImmediateEnrichmentRetry(scheduler: FakeScheduler(clock: clock)), callbackQueue: nil
            )
            var notification = Self.photo(1, in: "903", at: now)
            notification.tenantHost = host
            let preview: Data? = await withCheckedContinuation { continuation in
                enricher.enrich(notification: notification, channelId: "903") { _, attachment in
                    continuation.resume(returning: attachment?.previewData)
                }
            }
            #expect(requests.value == 2)
            #expect(preview == Self.png)
        }
    }

    @Test("A held member lookup rejection cannot suppress requests to the newly selected tenant")
    func heldMemberLookupRejectionDoesNotBlockNewTenant() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            let statusFile = dir.appendingPathComponent("config.json")
            let suffix = UUID().uuidString.lowercased()
            let hostA = "a-\(suffix).example.invalid"
            let hostB = "b-\(suffix).example.invalid"
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(hostA)', 'SESSION', 'fixture-a', 100, 100);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(hostB)', 'SESSION', 'fixture-b', 100, 100);")
            }
            func selectTenant(_ host: String) throws {
                try #"{"currentTenantId":1,"tenantDomains":[{"id":1,"accessDomainName":"\#(host)"}]}"#
                    .write(to: statusFile, atomically: true, encoding: .utf8)
            }

            let requestStarted = DispatchSemaphore(value: 0)
            let releaseRejection = DispatchSemaphore(value: 0)
            let rejectionSent = LockedBox(false)
            let requestsToA = LockedArray<String>()
            let requestsToB = LockedArray<String>()
            StubURLProtocol.register(host: hostA) { request in
                requestsToA.append(try #require(request.url?.query))
                if requestsToA.elements.count == 1 {
                    requestStarted.signal()
                    guard releaseRejection.wait(timeout: .now() + 30) == .success else {
                        throw URLError(.timedOut)
                    }
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                rejectionSent.value = true
                return (response, Data())
            }
            StubURLProtocol.register(host: hostB) { request in
                let url = try #require(request.url)
                let query = try #require(url.query)
                requestsToB.append(query)
                let id = String(query.dropFirst("ids=".count))
                let payload = Data(#"{"result":{"contents":[{"id":"\#(id)","name":"Healthy tenant"}]}}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
            }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                releaseRejection.signal()
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: hostA)
                StubURLProtocol.unregister(host: hostB)
            }
            let resolver = DoorayDeepLinkResolver(configPath: statusFile.path)
            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: resolver, session: session,
                clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            func lookup(_ id: String) async -> [String: String] {
                await withCheckedContinuation { continuation in
                    enricher.resolveMemberNames(memberIds: [id]) { continuation.resume(returning: $0) }
                }
            }

            try selectTenant(hostB)
            let baseline = await lookup("901")
            try #require(baseline == ["901": "Healthy tenant"])
            try selectTenant(hostA)
            try #require(resolver.apiHost == hostA)
            let rejectedLookup = Task { await lookup("801") }
            let started = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: requestStarted.wait(timeout: .now() + 30) == .success)
                }
            }
            try #require(started)

            try selectTenant(hostB)
            try #require(resolver.apiHost == hostB)
            releaseRejection.signal()
            let rejected = await rejectedLookup.value
            try #require(rejectionSent.value)
            #expect(rejected.isEmpty)
            #expect(requestsToB.elements == ["ids=901"])

            let immediate = await lookup("902")
            #expect(immediate == ["902": "Healthy tenant"])
            #expect(requestsToB.elements == ["ids=901", "ids=902"])

            try selectTenant(hostA)
            let duringCooldown = await lookup("802")
            #expect(duringCooldown.isEmpty)
            #expect(requestsToA.elements == ["ids=801"])

            try selectTenant(hostB)
            clock.advance(by: 61)
            let afterCooldown = await lookup("903")
            #expect(afterCooldown == ["903": "Healthy tenant"])
            #expect(requestsToB.elements.last == "ids=903")
        }
    }

    @Test("Socket authorization uses the approved host and rejects unsafe URLs and host changes")
    func authorizeThreadSocket() async throws {
        try await withTempDirectoryAsync { dir in
            struct Resolver: DeepLinkResolverPort {
                let host: LockedBox<String>
                var apiHost: String? { host.value }
                func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
            }
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'socket-test-cookie', 100, 100);")
            }
            let host = "socket-authorization.dooray.com"
            let resolver = Resolver(host: LockedBox(host))
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let path = LockedBox("/socket%20path")
            let changeHost = LockedBox(false)
            let memberId = LockedBox("90")
            StubURLProtocol.register(host: host) { request in
                #expect(request.httpMethod == "GET")
                #expect(request.url?.path == "/messenger/v1/api/members/me")
                #expect(request.url?.query == "v=0.2.0")
                #expect(request.value(forHTTPHeaderField: "Cookie") == "SESSION=socket-test-cookie")
                if changeHost.value { resolver.host.value = "changed.dooray.com" }
                let data = try JSONSerialization.data(withJSONObject: [
                    "result": ["content": ["id": memberId.value, "accessToken": "a+&=#%", "websocketUrl": path.value]],
                ])
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, data)
            }
            defer { StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: resolver, session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            let initialGeneration = enricher.observedAccountGeneration
            #expect(enricher.confirmedRoomAccountGeneration(forHost: host) == nil)
            let authorization = try #require(await enricher.authorizeThreadSocket())
            #expect(enricher.observedAccountGeneration == initialGeneration)
            #expect(enricher.confirmedRoomAccountGeneration(forHost: host, memberId: "90") == initialGeneration)
            let request = authorization.request
            let components = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(authorization.memberId == "90")
            #expect(components.scheme == "wss")
            #expect(components.host == host)
            #expect(components.percentEncodedPath == "/socket%20path")
            #expect(components.percentEncodedQuery?.contains("%2B") == true)
            #expect(components.queryItems == [URLQueryItem(name: "token", value: "a+&=#%")])
            #expect(request.value(forHTTPHeaderField: "Origin") == "https://\(host)")
            #expect(request.value(forHTTPHeaderField: "Cookie") == "SESSION=socket-test-cookie")
            for rejectedPath in ["socket", "wss://\(host)/socket", "//outside.example/socket", "/\\outside.example", "/socket?", "/socket#"] {
                path.value = rejectedPath
                #expect(await enricher.authorizeThreadSocket() == nil)
            }
            path.value = "/socket"
            #expect(await enricher.authorizeThreadSocket()?.memberId == "90")
            #expect(enricher.observedAccountGeneration == initialGeneration)
            memberId.value = "91"
            #expect(await enricher.authorizeThreadSocket()?.memberId == "91")
            let newGeneration = enricher.observedAccountGeneration
            #expect(newGeneration != initialGeneration)
            #expect(enricher.confirmedRoomAccountGeneration(forHost: host, memberId: "90") == nil)
            #expect(enricher.confirmedRoomAccountGeneration(forHost: host, memberId: "91") == newGeneration)

            memberId.value = "92"
            changeHost.value = true
            #expect(await enricher.authorizeThreadSocket() == nil)
            #expect(enricher.observedAccountGeneration == newGeneration)
        }
    }

    @Test("Socket authorization accepts only the current session's retry response",
          arguments: [false, true])
    func socketAuthorizationAfterSessionRotation(rotateDuringRetry: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "socket-session-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("replacement.sqlite")
            let later = dir.appendingPathComponent("later.sqlite")
            func fixture(_ url: URL, _ label: String) {
                withTempSQLiteDB(at: url.path) { db in
                    execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                    execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', '\(label)', 100, 100);")
                }
            }
            fixture(cookieDB, "fixture-a")
            fixture(replacement, "fixture-b")
            fixture(later, "fixture-c")

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let requests = LockedBox(0)
            StubURLProtocol.register(host: host) { request in
                let number = requests.withLock { $0 += 1; return $0 }
                #expect(request.value(forHTTPHeaderField: "Cookie") == (number == 1 ? "SESSION=fixture-a" : "SESSION=fixture-b"))
                if number == 1 || rotateDuringRetry {
                    try FileManager.default.removeItem(at: cookieDB)
                    try FileManager.default.moveItem(at: number == 1 ? replacement : later, to: cookieDB)
                }
                let response = HTTPURLResponse(
                    url: try #require(request.url), statusCode: number == 1 ? 401 : 200,
                    httpVersion: nil, headerFields: nil
                )!
                let payload = #"{"result":{"content":{"id":"91","accessToken":"synthetic","websocketUrl":"/socket"}}}"#
                return (response, number == 1 ? Data() : Data(payload.utf8))
            }
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let clock = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB.path, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )

            let authorization = await enricher.authorizeThreadSocket()
            #expect(requests.value == 2)
            if rotateDuringRetry {
                #expect(authorization == nil)
            } else {
                #expect(authorization?.memberId == "91")
                #expect(authorization?.request.value(forHTTPHeaderField: "Cookie") == "SESSION=fixture-b")
            }
        }
    }

    @Test("Server-only replies retain raw text separately from display text",
          arguments: [(0, "if ready:\n    deploy()"), (10, #"{"type":0,"text":"if ready:\n    deploy()"}"#)])
    func serverPlainReplyBodyFidelity(type: Int, wireText: String) async throws {
        let reply = try await serverReply(wireText: wireText, type: type)
        #expect(reply.body == wireText, "Observed body: \(reply.body.debugDescription)")
        #expect(reply.cleanBody == "if ready:\ndeploy()")
    }

    @Test("System records stay out of watcher output, recent history, and board summaries", .timeLimit(.minutes(1)))
    func systemRecordsDoNotBecomeReplies() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.example.dooray.com', 'SESSION', 'synthetic-event-token', 100, 100);")
            }
            let host = "event-separation.example.dooray.com"
            let channelId = "7101"
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore()
            let calendar = SystemCalendar()
            let ms = Int64(clock.now().timeIntervalSince1970 * 1000)
            let previous = "초기 답글에서 확인한 테스트 결과를 바탕으로 다음 번에 검사할 항목을 정리했습니다."
            let reply = "새 답글에서 남은 검사 항목을 모두 확인했으며 수정할 부분은 별도 목록에 정리했습니다."
            let event = #"{"type":"sampleMember","sampleMember":{"host":"9001"}}"#
            func log(_ id: String, seq: Int, type: Int, text: String, at: Int64) -> [String: Any] {
                ["id": id, "seq": seq, "type": type, "channelId": channelId, "sentAt": at, "text": text, "senderName": "발신 예시"]
            }
            let visibleLogs = [
                "1": log("1", seq: 1, type: 0, text: previous, at: ms),
                "2": log("2", seq: 2, type: 1, text: event, at: ms + 1),
            ]
            var eventLog = log("3", seq: 3, type: 1, text: event, at: ms + 500)
            eventLog["attachments"] = [["title": "보이면 안 되는 첨부"]]
            var liveLogs = visibleLogs
            liveLogs["3"] = eventLog
            liveLogs["4"] = log("4", seq: 4, type: 10, text: #"{"type":0,"text":"\#(reply)"}"#, at: ms + 1_000)
            func payload(seq: Int, readSeq: Int, logs: [String: [String: Any]]) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["result": [
                    "content": [
                        "type": "thread", "channelId": channelId, "parentChannelId": "7100", "parentChannelLogId": "0",
                        "memberId": "9000", "members": ["9000"],
                        "seq": seq, "readSeq": readSeq, "unreadCount": seq - readSeq,
                        "updatedAt": ms,
                    ],
                    "references": [
                        "channelMap": ["7100": ["title": "테스트 대화방"]],
                        "channelLogMap": logs.merging(["0": ["channelId": "7100", "type": 1, "sentAt": ms, "text": event]]) { old, _ in old },
                    ],
                ]])
            }
            let payloads = [
                try payload(seq: 2, readSeq: 0, logs: visibleLogs),
                try payload(seq: 4, readSeq: 0, logs: liveLogs),
                try payload(seq: 4, readSeq: 4, logs: liveLogs),
            ]
            let phase = LockedBox(0)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            StubURLProtocol.register(host: host) { request in
                let isDetail = request.url?.path == "/messenger/v1/api/channel/\(channelId)"
                let response = HTTPURLResponse(url: request.url!, statusCode: isDetail ? 200 : 404, httpVersion: nil, headerFields: nil)!
                return (response, isDetail ? payloads[phase.value] : Data())
            }
            defer { StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: enricher, settingsStore: settings, memberIdProvider: { "9000" },
                clock: clock, monotonicClock: clock, calendar: calendar,
                scheduler: scheduler, callbackQueue: nil
            )
            let emitted = LockedArray<DoorayNotification>()
            let (emittedStream, emittedSink) = AsyncStream<Void>.makeStream()
            let reads = LockedArray<String>()
            let (readsStream, readsSink) = AsyncStream<Void>.makeStream()
            defer {
                emittedSink.finish()
                readsSink.finish()
            }
            watcher.onNotifications = { items in
                items.forEach { emitted.append($0) }
                if !items.isEmpty { emittedSink.yield(()) }
            }
            watcher.onThreadReadThrough = { id, _, _, _ in
                reads.append(id)
                readsSink.yield(())
            }
            watcher.start()
            defer { watcher.stop() }
            watcher.seedThreadCandidates([channelId])

            let baselineDeadline = Date().addingTimeInterval(30)
            while watcher.recentNotifications.isEmpty && Date() < baselineDeadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            #expect(watcher.recentNotifications.map(\.cleanBody) == [previous])
            #expect(emitted.elements.isEmpty)

            phase.value = 1
            scheduler.advance(by: 60, drain: watcher.flushForTesting)
            var emittedIter = emittedStream.makeAsyncIterator()
            if emitted.elements.isEmpty {
                _ = await emittedIter.next()
            }
            #expect(emitted.elements.map(\.cleanBody) == [reply])
            #expect(emitted.elements.first?.body == #"{"type":0,"text":"\#(reply)"}"#)
            #expect(emitted.elements.first?.title == "테스트 대화방 | 글타래")
            let recent = watcher.recentNotifications
            #expect(recent.map(\.cleanBody) == [reply, previous])

            let board = BoardEngine(clock: clock, calendar: calendar, settingsStore: settings, scheduler: scheduler)
            let summaryInputs = board.showBatch(recent).compactMap { effect -> ChannelCard? in
                guard case let .requestCardSummary(card, _) = effect else { return nil }
                return card
            }
            let summary = try #require(summaryInputs.first)
            #expect(Set(summary.messages.map(\.cleanBody)) == Set([reply, previous]))
            #expect(summary.messages.allSatisfy { $0.attachment == nil })

            phase.value = 2
            scheduler.advance(by: 60, drain: watcher.flushForTesting)
            var readsIter = readsStream.makeAsyncIterator()
            if reads.elements.isEmpty {
                _ = await readsIter.next()
            }
            #expect(reads.elements == [channelId])
            #expect(emitted.elements.map(\.cleanBody) == [reply])
        }
    }
}
