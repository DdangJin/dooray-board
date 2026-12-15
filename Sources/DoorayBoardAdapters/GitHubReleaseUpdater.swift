import CryptoKit
import DoorayBoardCore
import Foundation

struct BoundedReleaseTransfer {
    typealias Outcome = Result<(HTTPURLResponse, Data), AppUpdateError>

    let configuration: URLSessionConfiguration
    let allowedHosts: Set<String>

    @discardableResult
    func start(
        _ request: URLRequest,
        maxBytes: Int,
        destination: URL?,
        completion: @escaping @Sendable (Outcome) -> Void
    ) -> @Sendable (AppUpdateError) -> Void {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let delegate = TransferDelegate(
            allowedHosts: allowedHosts,
            maxBytes: maxBytes,
            destination: destination,
            completion: completion
        )
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        session.dataTask(with: request).resume()

        return { error in
            queue.addOperation {
                delegate.finish(.failure(error), in: session)
            }
        }
    }

    // All mutable state, including cancellation and cleanup, belongs to the serial delegate queue.
    private final class TransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let allowedHosts: Set<String>
        private let maxBytes: Int
        private let destination: URL?
        private var completion: (@Sendable (Outcome) -> Void)?
        private var response: HTTPURLResponse?
        private var body = Data()
        private var received = 0
        private var file: FileHandle?
        private var createdDestination = false

        init(
            allowedHosts: Set<String>,
            maxBytes: Int,
            destination: URL?,
            completion: @escaping @Sendable (Outcome) -> Void
        ) {
            self.allowedHosts = allowedHosts
            self.maxBytes = maxBytes
            self.destination = destination
            self.completion = completion
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            let trusted = GitHubReleaseUpdater.shouldFollowRedirect(to: request.url, allowedHosts: allowedHosts)
            completionHandler(trusted ? request : nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard completion != nil else {
                completionHandler(.cancel)
                return
            }
            let earlyResult: Outcome
            if let http = response as? HTTPURLResponse {
                if http.statusCode != 200 {
                    // Callers need headers, not the body, for 304, rate limits and other HTTP errors.
                    earlyResult = .success((http, Data()))
                } else if http.expectedContentLength > Int64(maxBytes) {
                    earlyResult = .failure(.invalidResponse)
                } else {
                    do {
                        if let destination {
                            try Data().write(to: destination, options: .withoutOverwriting)
                            createdDestination = true
                            file = try FileHandle(forWritingTo: destination)
                        }
                        self.response = http
                        completionHandler(.allow)
                        return
                    } catch {
                        earlyResult = .failure(.installFailed(error.localizedDescription))
                    }
                }
            } else {
                earlyResult = .failure(.invalidResponse)
            }
            completionHandler(.cancel)
            finish(earlyResult, in: session)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard completion != nil else { return }
            guard data.count <= maxBytes - received else {
                finish(.failure(.invalidResponse), in: session)
                return
            }
            do {
                if let file {
                    try file.write(contentsOf: data)
                } else {
                    body.append(data)
                }
                received += data.count
            } catch {
                finish(.failure(.installFailed(error.localizedDescription)), in: session)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(.network(error.localizedDescription)), in: session)
            } else if let response {
                finish(.success((response, body)), in: session)
            } else {
                finish(.failure(.invalidResponse), in: session)
            }
        }

        func finish(_ outcome: Outcome, in session: URLSession) {
            guard let completion else { return }
            self.completion = nil
            var outcome = outcome
            do {
                try file?.close()
            } catch {
                if case .success = outcome {
                    outcome = .failure(.installFailed(error.localizedDescription))
                }
            }
            file = nil
            if case .failure = outcome, createdDestination, let destination {
                try? FileManager.default.removeItem(at: destination)
            }
            session.invalidateAndCancel()
            completion(outcome)
        }
    }
}

/// Checks GitHub Releases (Mode A) and optionally performs SHA-256 verified
/// in-place DMG installation into `/Applications` on explicit user request (Mode B).
public final class GitHubReleaseUpdater: AppUpdaterPort, @unchecked Sendable {
    public static let maxMetadataBytes = 256 * 1024
    public static let maxChecksumsBytes = 64 * 1024
    public static let maxDMGBytes = 50 * 1024 * 1024

    public static func shouldFollowRedirect(
        to url: URL?,
        allowedHosts: Set<String> = AppUpdatePolicy.defaultTrustedHosts
    ) -> Bool {
        guard let url else { return false }
        return AppUpdatePolicy.isTrustedGitHubURL(url, allowedHosts: allowedHosts)
    }

    private let owner: String
    private let repo: String
    private let apiBaseURL: URL
    private let allowedHosts: Set<String>
    public let currentVersion: String
    private let bundlePath: String
    private let homeDirectory: String
    private let transfer: BoundedReleaseTransfer
    private let logger: (any LoggerPort)?
    private let cacheLock = NSLock()
    private var lastETag: String?
    private var lastCachedRelease: AppReleaseInfo?
    private var isInstallingUpdate = false

    public init(
        owner: String = "DdangJin",
        repo: String = "dooray-board",
        apiBaseURL: URL = URL(string: "https://api.github.com")!,
        allowedHosts: Set<String> = AppUpdatePolicy.defaultTrustedHosts,
        currentVersion: String = AppConstants.appVersion,
        bundlePath: String = Bundle.main.bundlePath,
        homeDirectory: String = NSHomeDirectory(),
        session: URLSession? = nil,
        logger: (any LoggerPort)? = nil
    ) {
        self.owner = owner
        self.repo = repo
        self.apiBaseURL = apiBaseURL
        self.allowedHosts = allowedHosts
        self.currentVersion = currentVersion
        self.bundlePath = bundlePath
        self.homeDirectory = homeDirectory
        let configuration: URLSessionConfiguration
        if let session {
            configuration = session.configuration
        } else {
            configuration = .ephemeral
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 180
            configuration.httpShouldSetCookies = false
        }
        self.transfer = BoundedReleaseTransfer(configuration: configuration, allowedHosts: allowedHosts)
        self.logger = logger
    }

    public var canInstallInPlace: Bool {
        AppUpdatePolicy.canInstallInPlace(bundlePath: bundlePath, homeDirectory: homeDirectory)
    }

    public func checkLatestRelease(
        completion: @escaping @Sendable (Result<AppReleaseInfo?, AppUpdateError>) -> Void
    ) {
        let endpoint = apiBaseURL
            .appendingPathComponent("repos")
            .appendingPathComponent(owner)
            .appendingPathComponent(repo)
            .appendingPathComponent("releases")
            .appendingPathComponent("latest")
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DoorayBoard/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let cachedETag = cacheLock.withLock { lastETag }
        if let cachedETag, !cachedETag.isEmpty {
            request.setValue(cachedETag, forHTTPHeaderField: "If-None-Match")
        }

        let currentVer = currentVersion
        let hosts = allowedHosts
        let logger = self.logger
        transfer.start(request, maxBytes: Self.maxMetadataBytes, destination: nil) { [self] outcome in
            let http: HTTPURLResponse
            let data: Data
            switch outcome {
            case .success(let payload):
                (http, data) = payload
            case .failure(let error):
                if case .network = error {
                    logger?.log("updater", "checkFailed", level: .warning, fields: ["reason": "network"])
                }
                completion(.failure(error))
                return
            }
            if http.statusCode == 304 {
                let cached = self.cacheLock.withLock { self.lastCachedRelease }
                completion(.success(cached))
                return
            }
            if http.statusCode == 403,
               http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                logger?.log("updater", "checkFailed", level: .warning, fields: [
                    "reason": "rateLimited", "statusCode": .number(http.statusCode),
                ])
                completion(.failure(.network("GitHub API 요청 한도 초과 — 잠시 후 다시 시도해 주세요.")))
                return
            }
            guard http.statusCode == 200 else {
                logger?.log("updater", "checkFailed", level: .warning, fields: [
                    "reason": "httpStatus", "statusCode": .number(http.statusCode),
                ])
                completion(.failure(.network("HTTP \(http.statusCode)")))
                return
            }
            let parsed = AppUpdatePolicy.parseLatestReleaseResult(
                data,
                currentVersion: currentVer,
                allowedHosts: hosts
            )
            let release: AppReleaseInfo?
            switch parsed {
            case .updateAvailable(let info):
                release = info
            case .upToDate:
                release = nil
            case .invalidResponse:
                logger?.log("updater", "checkFailed", level: .warning, fields: ["reason": "invalidResponse"])
                completion(.failure(.invalidResponse))
                return
            }
            let newETag = http.value(forHTTPHeaderField: "ETag")
            self.cacheLock.withLock {
                if let newETag, !newETag.isEmpty {
                    self.lastETag = newETag
                }
                self.lastCachedRelease = release
            }
            completion(.success(release))
        }
    }

    public func installUpdate(
        release: AppReleaseInfo,
        completion: @escaping @Sendable (Result<AppUpdateInstallResult, AppUpdateError>) -> Void
    ) {
        let acquired = cacheLock.withLock { () -> Bool in
            guard !isInstallingUpdate else { return false }
            isInstallingUpdate = true
            return true
        }
        guard acquired else {
            completion(.failure(.installFailed("이미 업데이트가 진행 중입니다.")))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                self.cacheLock.withLock { self.isInstallingUpdate = false }
            }
            let result = self.performInstallSync(release: release)
            completion(result)
        }
    }

    private func performInstallSync(release: AppReleaseInfo) -> Result<AppUpdateInstallResult, AppUpdateError> {
        guard canInstallInPlace else {
            return .failure(.notEligibleBundlePath)
        }
        guard let dmgURL = release.dmgDownloadURL,
              let sumsURL = release.sha256SumsURL,
              let dmgFilename = release.dmgFilename,
              AppUpdatePolicy.isTrustedGitHubURL(dmgURL, allowedHosts: allowedHosts),
              AppUpdatePolicy.isTrustedGitHubURL(sumsURL, allowedHosts: allowedHosts) else {
            return .failure(.missingAsset)
        }

        // 1. Download SHA256SUMS.txt
        let sumsData: Data
        switch transferSync(url: sumsURL, timeout: 15, maxBytes: Self.maxChecksumsBytes, destination: nil) {
        case .success(let data):
            sumsData = data
        case .failure(let err):
            return .failure(err)
        }
        guard let sumsText = String(data: sumsData, encoding: .utf8),
              let expectedHash = AppUpdatePolicy.parseExpectedSHA256(from: sumsText, filename: dmgFilename) else {
            return .failure(.invalidResponse)
        }

        // 2. Stream DMG download directly to temp file & verify incremental SHA-256 digest
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("dooray-board-update-\(UUID().uuidString)")
        let mountDir = tempDir.appendingPathComponent("mnt")
        let localDMG = tempDir.appendingPathComponent(dmgFilename)
        var didAttach = false

        defer {
            if didAttach {
                _ = runProcess("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force"])
            }
            try? fm.removeItem(at: tempDir)
        }

        do {
            try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        } catch {
            return .failure(.installFailed(error.localizedDescription))
        }

        switch downloadFileSync(url: dmgURL, destinationURL: localDMG, timeout: 180, maxBytes: Self.maxDMGBytes) {
        case .success(let actualDigest):
            guard actualDigest == expectedHash else {
                logger?.log("updater", "installFailed", level: .error, fields: ["reason": "checksumMismatch"])
                return .failure(.checksumMismatch)
            }
        case .failure(let err):
            return .failure(err)
        }

        // 3. Attach read-only, verify codesign, copy, and swap atomically

        let attachRes = runProcess("/usr/bin/hdiutil", arguments: [
            "attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, localDMG.path,
        ])
        guard attachRes.exitCode == 0 else {
            return .failure(.installFailed("DMG 마운트 실패 (\(attachRes.stderr))"))
        }
        didAttach = true

        let mountedApp = mountDir.appendingPathComponent("DoorayBoard.app")
        guard fm.fileExists(atPath: mountedApp.path) else {
            return .failure(.missingAsset)
        }

        let verifyRes = runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", mountedApp.path])
        guard verifyRes.exitCode == 0 else {
            return .failure(.invalidSignature)
        }
        let infoRes = runProcess("/usr/bin/codesign", arguments: ["-dv", mountedApp.path])
        let mayNeedTCCRegrant = AppUpdatePolicy.isAdHocSignature(codesignOutput: infoRes.stderr)

        // 4. Copy to sibling staging path inside parent directory (atomic rename on same volume)
        let targetURL = URL(fileURLWithPath: bundlePath)
        let parentURL = targetURL.deletingLastPathComponent()
        let pidSuffix = ProcessInfo.processInfo.processIdentifier
        let stagedAppURL = parentURL.appendingPathComponent(".DoorayBoard.app.new.\(pidSuffix)")
        let backupAppURL = parentURL.appendingPathComponent(".DoorayBoard.app.old.\(pidSuffix)")

        try? fm.removeItem(at: stagedAppURL)
        try? fm.removeItem(at: backupAppURL)

        let copyRes = runProcess("/usr/bin/ditto", arguments: [mountedApp.path, stagedAppURL.path])
        guard copyRes.exitCode == 0 else {
            try? fm.removeItem(at: stagedAppURL)
            return .failure(.installFailed("앱 복사 실패 (\(copyRes.stderr))"))
        }
        _ = runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagedAppURL.path])

        do {
            if fm.fileExists(atPath: targetURL.path) {
                try fm.moveItem(at: targetURL, to: backupAppURL)
            }
            try fm.moveItem(at: stagedAppURL, to: targetURL)
            if fm.fileExists(atPath: backupAppURL.path) {
                try? fm.removeItem(at: backupAppURL)
            }
        } catch {
            try? fm.removeItem(at: stagedAppURL)
            if !fm.fileExists(atPath: targetURL.path), fm.fileExists(atPath: backupAppURL.path) {
                try? fm.moveItem(at: backupAppURL, to: targetURL)
            }
            return .failure(.installFailed(error.localizedDescription))
        }

        logger?.log("updater", "installed", fields: ["mayNeedTCCRegrant": .bool(mayNeedTCCRegrant)])
        return .success(AppUpdateInstallResult(
            installedVersion: release.version,
            bundlePath: bundlePath,
            requiresRelaunch: true,
            mayNeedTCCRegrant: mayNeedTCCRegrant
        ))
    }

    private func transferSync(
        url: URL,
        timeout: TimeInterval,
        maxBytes: Int,
        destination: URL?
    ) -> Result<Data, AppUpdateError> {
        final class TransferBox: @unchecked Sendable {
            // Assigned once by the delegate before the semaphore makes it available.
            var outcome: BoundedReleaseTransfer.Outcome!
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("DoorayBoard/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let box = TransferBox()
        let completed = DispatchSemaphore(value: 0)
        let cancel = transfer.start(request, maxBytes: maxBytes, destination: destination) { result in
            box.outcome = result
            completed.signal()
        }
        if completed.wait(timeout: .now() + timeout + 5.0) == .timedOut {
            let error = AppUpdateError.network(destination == nil ? "요청 시간 초과" : "다운로드 시간 초과")
            cancel(error)
            // Wait for the delegate to close the destination before the caller removes its directory.
            completed.wait()
            return .failure(error)
        }

        return box.outcome.flatMap { http, data in
            guard http.statusCode == 200 else {
                return .failure(.network("HTTP \(http.statusCode)"))
            }
            return .success(data)
        }
    }

    private func downloadFileSync(
        url: URL,
        destinationURL: URL,
        timeout: TimeInterval,
        maxBytes: Int
    ) -> Result<String, AppUpdateError> {
        if case .failure(let error) = transferSync(
            url: url, timeout: timeout, maxBytes: maxBytes, destination: destinationURL
        ) {
            return .failure(error)
        }

        // Incremental SHA-256 without loading the entire DMG into memory.
        guard let fh = try? FileHandle(forReadingFrom: destinationURL) else {
            return .failure(.installFailed("다운로드된 파일 열기 실패"))
        }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try fh.read(upToCount: 65_536) ?? Data()
            } catch {
                return .failure(.installFailed(error.localizedDescription))
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .success(digest)
    }

    private func runProcess(
        _ executablePath: String,
        arguments: [String],
        timeout: TimeInterval = 60.0
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var outData = Data()
            private var errData = Data()

            func setOut(_ data: Data) {
                lock.lock()
                outData = data
                lock.unlock()
            }

            func setErr(_ data: Data) {
                lock.lock()
                errData = data
                lock.unlock()
            }

            func readAll() -> (out: Data, err: Data) {
                lock.lock()
                defer { lock.unlock() }
                return (outData, errData)
            }
        }
        let box = OutputBox()
        let ioGroup = DispatchGroup()
        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            exitSem.signal()
        }

        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            box.setOut(outPipe.fileHandleForReading.readDataToEndOfFile())
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            box.setErr(errPipe.fileHandleForReading.readDataToEndOfFile())
            ioGroup.leave()
        }

        if exitSem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = exitSem.wait(timeout: .now() + 2.0)
            _ = ioGroup.wait(timeout: .now() + 2.0)
            return (-1, "", "프로세스 실행 시간 초과 (\(Int(timeout))초)")
        }
        _ = ioGroup.wait(timeout: .now() + 5.0)
        let collected = box.readAll()
        return (
            proc.terminationStatus,
            String(decoding: collected.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            String(decoding: collected.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
