import DoorayBoardCore
import Foundation
import Testing
@testable import DoorayBoardAdapters

struct GitHubReleaseTransferTests {
    @Test("Oversized headers and cumulative body chunks are rejected without waiting for EOF", arguments: ["/oversized-header", "/oversized-chunks"])
    func rejectsOversizeBeforeEndOfStream(path: String) throws {
        let result = try fetch(path)
        guard case .failure(.invalidResponse) = result else {
            Issue.record("Expected size rejection, got \(result)")
            return
        }
    }

    @Test("Data at the exact cap is returned in memory or written to the destination")
    func acceptsExactLimit() throws {
        let (response, data) = try fetch("/exact-limit").get()
        #expect(response.statusCode == 200)
        #expect(data == Data("1234".utf8))

        try withTempDirectory { directory in
            let destination = directory.appendingPathComponent("update.dmg")
            let (_, body) = try fetch("/exact-limit", destination: destination).get()
            #expect(body.isEmpty)
            #expect(try Data(contentsOf: destination) == data)
        }
    }

    @Test("File transfers remove partial output after size rejection or network failure")
    func removesPartialFiles() throws {
        try withTempDirectory { directory in
            let destination = directory.appendingPathComponent("update.dmg")
            let oversized = try fetch("/oversized-chunks", destination: destination)
            guard case .failure(.invalidResponse) = oversized else {
                Issue.record("Expected size rejection, got \(oversized)")
                return
            }
            #expect(!FileManager.default.fileExists(atPath: destination.path))

            let failed = try fetch("/connection-lost", destination: destination)
            guard case .failure(.network) = failed else {
                Issue.record("Expected a network failure, got \(failed)")
                return
            }
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
    }

    @Test("An unwritable destination is an installation error, not a network error")
    func reportsDestinationFailure() throws {
        try withTempDirectory { directory in
            let missing = directory.appendingPathComponent("missing/update.dmg")
            let result = try fetch("/exact-limit", destination: missing)
            guard case .failure(.installFailed) = result else {
                Issue.record("Expected an installation failure, got \(result)")
                return
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    private func fetch(_ path: String, destination: URL? = nil) throws -> Result<(HTTPURLResponse, Data), AppUpdateError> {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedReleaseURLProtocol.self]
        config.timeoutIntervalForResource = 10
        let url = URL(string: "https://release-transfer.example.invalid\(path)")!
        let request = URLRequest(url: url, timeoutInterval: 10)
        let transfer = BoundedReleaseTransfer(configuration: config, allowedHosts: [url.host!])
        let completed = DispatchSemaphore(value: 0)
        let result = LockedBox<Result<(HTTPURLResponse, Data), AppUpdateError>?>(nil)
        let cancel = transfer.start(request, maxBytes: 4, destination: destination) {
            result.value = $0
            completed.signal()
        }
        if completed.wait(timeout: .now() + 2) == .timedOut {
            cancel(.network("The test stopped an unfinished transfer"))
            Issue.record("Transfer did not finish before the offline test deadline for \(path)")
            throw AppUpdateError.network("Unfinished transfer")
        }
        return try #require(result.value)
    }
}

private final class ChunkedReleaseURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        // Without a declared media type, Foundation can hold the response for sniffing
        // until EOF, masking whether the transfer itself can reject an unfinished stream.
        var headers = ["Content-Type": "application/octet-stream", "X-Content-Type-Options": "nosniff"]
        if url.path == "/oversized-header" { headers["Content-Length"] = "5" }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch url.path {
        case "/oversized-header":
            break  // No body or EOF: headers alone must abort the transfer.
        case "/oversized-chunks":
            client?.urlProtocol(self, didLoad: Data("12".utf8))
            client?.urlProtocol(self, didLoad: Data("345".utf8))
        case "/exact-limit":
            client?.urlProtocol(self, didLoad: Data("12".utf8))
            client?.urlProtocol(self, didLoad: Data("34".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case "/connection-lost":
            client?.urlProtocol(self, didLoad: Data("12".utf8))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    override func stopLoading() {}
}
