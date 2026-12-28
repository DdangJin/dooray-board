@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Member name resolution")
struct MemberNameResolutionTests {
    private struct StubDeepLinkResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    @Test("A batch returns all names without growing the cache beyond its limit")
    func namesBeyondCacheCapacity() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'fixture', 100, 100);")
            }
            let host = "member-capacity.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: session,
                scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            let requests = LockedArray<[String]>()
            StubURLProtocol.register(host: host) { request in
                guard let url = request.url, url.path == "/v2/wapi/members",
                      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first,
                      query.name == "ids", let value = query.value,
                      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                    throw URLError(.badURL)
                }
                let ids = value.split(separator: ",").map(String.init)
                requests.append(ids)
                let contents = ids.map { ["id": $0, "name": "Member \($0)"] }
                return (response, try JSONSerialization.data(withJSONObject: ["result": ["contents": contents]]))
            }
            defer { StubURLProtocol.unregister(host: host) }

            let expected = Dictionary(uniqueKeysWithValues: (1000...1500).map { ("\($0)", "Member \($0)") })
            let ids = Set(expected.keys)
            func resolve() async -> [String: String] {
                await withCheckedContinuation { continuation in
                    enricher.resolveMemberNames(memberIds: ids) { continuation.resume(returning: $0) }
                }
            }
            let first = await resolve()
            #expect(first.count == expected.count)
            #expect(first.allSatisfy { expected[$0.key] == $0.value })
            #expect(requests.elements.flatMap { $0 }.count == expected.count)

            requests.removeAll()
            let second = await resolve()
            #expect(second.count == expected.count)
            #expect(second.allSatisfy { expected[$0.key] == $0.value })
            #expect(requests.elements.map(\.count) == [1])
        }
    }
}
