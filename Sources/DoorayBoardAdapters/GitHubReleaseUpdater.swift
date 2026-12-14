import CryptoKit
import DoorayBoardCore
import Foundation

private final class TrustedGitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let allowedHosts: Set<String>

    init(allowedHosts: Set<String>) {
        self.allowedHosts = allowedHosts
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if GitHubReleaseUpdater.shouldFollowRedirect(to: request.url, allowedHosts: allowedHosts) {
            completionHandler(request)
        } else {
            completionHandler(nil)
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
    private let session: URLSession
    private let ownsSession: Bool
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
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 180
            config.httpShouldSetCookies = false
            self.session = URLSession(
                configuration: config,
                delegate: TrustedGitHubRedirectDelegate(allowedHosts: allowedHosts),
                delegateQueue: nil
            )
            self.ownsSession = true
        }
        self.logger = logger
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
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
        session.dataTask(with: request) { [self] data, response, error in
            if let error {
                logger?.log("[updater] check failed: \(error.localizedDescription)")
                completion(.failure(.network(error.localizedDescription)))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(.invalidResponse))
                return
            }
            if http.statusCode == 304 {
                let cached = self.cacheLock.withLock { self.lastCachedRelease }
                completion(.success(cached))
                return
            }
            if http.statusCode == 403,
               http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                logger?.log("[updater] rate limit exceeded (HTTP 403)")
                completion(.failure(.network("GitHub API 요청 한도 초과 — 잠시 후 다시 시도해 주세요.")))
                return
            }
            guard http.statusCode == 200, let data else {
                logger?.log("[updater] check HTTP \(http.statusCode)")
                completion(.failure(.network("HTTP \(http.statusCode)")))
                return
            }
            guard data.count <= Self.maxMetadataBytes else {
                logger?.log("[updater] metadata payload too large (\(data.count) bytes)")
                completion(.failure(.invalidResponse))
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
                logger?.log("[updater] malformed release JSON or untrusted release URL")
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
        }.resume()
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
        switch fetchDataSync(url: sumsURL, timeout: 15, maxBytes: Self.maxChecksumsBytes) {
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
                logger?.log("[updater] SHA-256 mismatch for \(dmgFilename)")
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

        logger?.log("[updater] installed v\(release.version) to \(bundlePath) (adhoc=\(mayNeedTCCRegrant))")
        return .success(AppUpdateInstallResult(
            installedVersion: release.version,
            bundlePath: bundlePath,
            requiresRelaunch: true,
            mayNeedTCCRegrant: mayNeedTCCRegrant
        ))
    }

    private func fetchDataSync(url: URL, timeout: TimeInterval, maxBytes: Int) -> Result<Data, AppUpdateError> {
        final class FetchBox: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("DoorayBoard/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let box = FetchBox()
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: req) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 5.0) == .timedOut {
            task.cancel()
            return .failure(.network("요청 시간 초과"))
        }

        if let error = box.error {
            return .failure(.network(error.localizedDescription))
        }
        guard let http = box.response as? HTTPURLResponse else {
            return .failure(.invalidResponse)
        }
        guard http.statusCode == 200, let data = box.data else {
            return .failure(.network("HTTP \(http.statusCode)"))
        }
        if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBytes) {
            logger?.log("[updater] expectedContentLength too large (\(http.expectedContentLength) > \(maxBytes))")
            return .failure(.invalidResponse)
        }
        guard data.count <= maxBytes else {
            logger?.log("[updater] payload too large (\(data.count) bytes > \(maxBytes))")
            return .failure(.invalidResponse)
        }
        return .success(data)
    }

    private func downloadFileSync(
        url: URL,
        destinationURL: URL,
        timeout: TimeInterval,
        maxBytes: Int
    ) -> Result<String, AppUpdateError> {
        final class DownloadBox: @unchecked Sendable {
            var tempURL: URL?
            var response: URLResponse?
            var error: Error?
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("DoorayBoard/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let box = DownloadBox()
        let sem = DispatchSemaphore(value: 0)
        let task = session.downloadTask(with: req) { tempURL, response, error in
            if let tempURL {
                let fm = FileManager.default
                try? fm.removeItem(at: destinationURL)
                do {
                    try fm.moveItem(at: tempURL, to: destinationURL)
                    box.tempURL = destinationURL
                } catch {
                    box.error = error
                }
            }
            box.response = response
            if box.error == nil {
                box.error = error
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 5.0) == .timedOut {
            task.cancel()
            return .failure(.network("다운로드 시간 초과"))
        }

        if let error = box.error {
            return .failure(.network(error.localizedDescription))
        }
        guard let http = box.response as? HTTPURLResponse else {
            return .failure(.invalidResponse)
        }
        guard http.statusCode == 200, box.tempURL != nil else {
            return .failure(.network("HTTP \(http.statusCode)"))
        }
        if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBytes) {
            logger?.log("[updater] expectedContentLength too large (\(http.expectedContentLength) > \(maxBytes))")
            return .failure(.invalidResponse)
        }

        // Incremental SHA-256 & byte cap verification without loading the entire DMG into memory.
        guard let fh = try? FileHandle(forReadingFrom: destinationURL) else {
            return .failure(.installFailed("다운로드된 파일 열기 실패"))
        }
        defer { try? fh.close() }
        var hasher = SHA256()
        var totalBytes = 0
        while true {
            let chunk: Data
            do {
                chunk = try fh.read(upToCount: 65_536) ?? Data()
            } catch {
                return .failure(.installFailed(error.localizedDescription))
            }
            if chunk.isEmpty { break }
            totalBytes += chunk.count
            if totalBytes > maxBytes {
                logger?.log("[updater] downloaded DMG too large (\(totalBytes) bytes > \(maxBytes))")
                return .failure(.invalidResponse)
            }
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
