import CryptoKit
import Darwin
import DoorayBoardCore
import Foundation
import MachO
import MachO.dyld.utils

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
/// in-place DMG installation into `/Applications` or `~/Applications` on explicit user request (Mode B).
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
    // An injected session may allow more time than this updater's own.
    private let requestTimeout: TimeInterval
    private let cacheLock = NSLock()
    private var cachedResponse: (etag: String?, release: AppReleaseInfo?) = (nil, nil)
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
        self.requestTimeout = configuration.timeoutIntervalForRequest
        self.transfer = BoundedReleaseTransfer(configuration: configuration, allowedHosts: allowedHosts)
        self.logger = logger
    }

    public var inPlaceInstallRefusal: AppUpdateError? {
        AppUpdatePolicy.inPlaceInstallRefusal(bundlePath: bundlePath, homeDirectory: homeDirectory,
                                             canWriteToDirectory: UpdateBundleSwap.canInstall)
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
        request.timeoutInterval = requestTimeout
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DoorayBoard/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let cached = cacheLock.withLock { cachedResponse }
        if let etag = cached.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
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
                completion(cached.etag == nil ? .failure(.invalidResponse) : .success(cached.release))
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
            let etag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.isEmpty ? nil : $0 }
            self.cacheLock.withLock {
                self.cachedResponse = (etag, release)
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
        if let refusal = inPlaceInstallRefusal {
            return .failure(refusal)
        }
        guard let dmgURL = release.dmgDownloadURL,
              let sumsURL = release.sha256SumsURL,
              let dmgFilename = release.dmgFilename,
              AppUpdatePolicy.isTrustedGitHubURL(dmgURL, allowedHosts: allowedHosts),
              AppUpdatePolicy.isTrustedGitHubURL(sumsURL, allowedHosts: allowedHosts) else {
            return .failure(.missingAsset)
        }

        let swap: UpdateBundleSwap
        do {
            swap = try UpdateBundleSwap(at: URL(fileURLWithPath: bundlePath))
        } catch {
            return .failure(.installFailed(error.localizedDescription))
        }

        // 1. Download the selected DMG's checksum manifest.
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
        enum ImageState { case detached, attached, unconfirmed }
        var imageState = ImageState.detached

        defer {
            if imageState == .detached {
                try? fm.removeItem(at: tempDir)
            }
        }

        func detachImage() throws(AppUpdateError) {
            let result = runProcess("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force"])
            guard result.exitCode == 0 else {
                imageState = .unconfirmed
                throw .installFailed(
                    "업데이트 디스크 이미지를 분리하지 못했습니다. 디스크 유틸리티에서 \(mountDir.path)의 이미지를 추출한 뒤 \(tempDir.path) 폴더를 삭제하고 다시 시도해 주세요."
                )
            }
            imageState = .detached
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

        // 3. Attach read-only and verify the update before staging it.
        let attachRes = runProcess("/usr/bin/hdiutil", arguments: [
            "attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, localDMG.path,
        ])
        guard attachRes.exitCode == 0 else {
            let failure = "DMG 마운트 실패 (\(attachRes.stderr))"
            imageState = .unconfirmed
            // A timed-out attach may still change the disk-image inventory. A
            // snapshot taken before it exits cannot authorize scratch deletion.
            if !attachRes.mayStillBeRunning, cleanUpFailedAttachment(of: localDMG) {
                imageState = .detached
                return .failure(.installFailed(failure))
            }
            return .failure(.installFailed(
                "\(failure) 이미지 연결 작업이 끝난 뒤 디스크 유틸리티에서 \(localDMG.path)의 이미지가 연결되어 있으면 추출해 주세요. 연결이 해제된 것을 확인한 뒤 \(tempDir.path) 폴더를 삭제하고 다시 시도해 주세요."
            ))
        }
        imageState = .attached
        let mountedApp = mountDir.appendingPathComponent("DoorayBoard.app")

        do {
            guard fm.fileExists(atPath: mountedApp.path) else {
                throw AppUpdateError.missingAsset
            }
            let verifyRes = runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", mountedApp.path])
            guard verifyRes.exitCode == 0 else {
                throw AppUpdateError.invalidSignature
            }
            let infoRes = runProcess("/usr/bin/codesign", arguments: ["-dv", mountedApp.path])
            let mayNeedTCCRegrant = AppUpdatePolicy.isAdHocSignature(codesignOutput: infoRes.stderr)

            // Prepare a private sibling copy and detach before replacing the installed app.
            let executablePath = "Contents/MacOS/DoorayBoard"
            let (identity, retainedWorkspace, executableEvidence) = try swap.install(validateStaged: { stagedApp, evidence in
                let executable = stagedApp.appendingPathComponent(executablePath)
                guard UpdateExecutableEvidence.token(at: executable) == evidence else {
                    throw AppUpdateError.installFailed("설치 준비 중 실행 파일이 바뀌어 기존 앱을 교체하지 않았습니다.")
                }
            }, validateExisting: { installedApp in
                guard let plist = Self.bundleInfo(at: installedApp),
                      (plist["CFBundleIdentifier"] as? String) == AppConstants.bundleID,
                      let installedVersion = plist["CFBundleShortVersionString"] as? String,
                      Self.hasUnlinkedExecutablePath(in: installedApp) else {
                    throw AppUpdateError.installFailed("설치 위치에서 DoorayBoard의 식별자 또는 버전을 확인할 수 없습니다. 기존 앱은 교체하지 않았습니다.")
                }
                guard AppUpdatePolicy.isNewer(remoteVersion: release.version, currentVersion: installedVersion) else {
                    throw AppUpdateError.installFailed("설치된 앱보다 새 버전인지 확인할 수 없어 기존 앱을 교체하지 않았습니다.")
                }
            }) { stagedAppURL -> String in
                let copyRes = runProcess("/usr/bin/ditto", arguments: [mountedApp.path, stagedAppURL.path])
                guard copyRes.exitCode == 0 else {
                    let failure = "앱 복사 실패 (\(copyRes.stderr))"
                    if copyRes.mayStillBeRunning {
                        // The copy can still be reading the image and writing to the workspace.
                        imageState = .unconfirmed
                        let workspace = stagedAppURL.deletingLastPathComponent()
                        throw UpdateBundleSwap.UnfinishedPreparation(cause: AppUpdateError.installFailed(
                            "\(failure) 기존 앱은 교체하지 않았습니다. 복사 작업이 끝난 뒤 디스크 유틸리티에서 \(localDMG.path)의 이미지가 연결되어 있으면 추출해 주세요. 연결 해제를 확인한 뒤 \(tempDir.path) 및 \(workspace.path) 폴더만 삭제하고 다시 시도해 주세요."
                        ))
                    }
                    throw AppUpdateError.installFailed(failure)
                }
                guard let plist = Self.bundleInfo(at: stagedAppURL),
                      (plist["CFBundleIdentifier"] as? String) == AppConstants.bundleID,
                      (plist["CFBundleShortVersionString"] as? String) == release.version,
                      (plist["CFBundleVersion"] as? String) == release.version else {
                    throw AppUpdateError.installFailed("다운로드한 앱의 식별자 또는 버전이 업데이트 정보와 일치하지 않습니다.")
                }
                let executable = stagedAppURL.appendingPathComponent(executablePath)
                let evidence = try validateExecutable(in: stagedAppURL, executable: executable, plist: plist)
                _ = runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagedAppURL.path])
                try detachImage()
                return evidence
            }

            logger?.log("updater", "installed", fields: [
                "mayNeedTCCRegrant": .bool(mayNeedTCCRegrant),
                "retainedWorkspace": .bool(retainedWorkspace != nil),
            ])
            return .success(AppUpdateInstallResult(
                installedVersion: release.version,
                bundlePath: bundlePath,
                bundleFileIdentity: identity,
                executableEvidence: executableEvidence,
                requiresRelaunch: true,
                mayNeedTCCRegrant: mayNeedTCCRegrant,
                retainedWorkspacePath: retainedWorkspace?.path
            ))
        } catch {
            if imageState == .attached {
                // A failure before staging still needs to release the image.
                do { try detachImage() }
                catch { return .failure(error) }
            }
            return .failure(error as? AppUpdateError ?? .installFailed(error.localizedDescription))
        }
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        var mayStillBeRunning = false
    }

    private func cleanUpFailedAttachment(of dmg: URL) -> Bool {
        let imagePath = dmg.resolvingSymlinksInPath().path

        func matchingImage() -> (confirmed: Bool, image: [String: Any]?) {
            let result = runProcess("/usr/bin/hdiutil", arguments: ["info", "-plist"])
            guard result.exitCode == 0,
                  let plist = try? PropertyListSerialization.propertyList(
                      from: Data(result.stdout.utf8), format: nil
                  ) as? [String: Any],
                  let images = plist["images"] as? [[String: Any]] else { return (false, nil) }
            var match: [String: Any]?
            for image in images {
                guard let path = image["image-path"] as? String, path.hasPrefix("/") else { return (false, nil) }
                if URL(fileURLWithPath: path).resolvingSymlinksInPath().path == imagePath {
                    guard match == nil else { return (false, nil) }
                    match = image
                }
            }
            return (true, match)
        }

        let (confirmed, match) = matchingImage()
        guard confirmed else { return false }
        guard let match else { return true }
        // The image may have a device but no mounted volume. Never detach a
        // device unless the inventory ties it to this private backing file.
        guard let entities = match["system-entities"] as? [[String: Any]],
              let device = entities.lazy.compactMap({ $0["dev-entry"] as? String }).first(where: {
                  let suffix = $0.dropFirst("/dev/disk".count).utf8
                  return $0.hasPrefix("/dev/disk") && !suffix.isEmpty && suffix.allSatisfy { (48...57).contains($0) }
              }),
              runProcess("/usr/bin/hdiutil", arguments: ["detach", device, "-force"]).exitCode == 0
        else { return false }
        let (verified, remaining) = matchingImage()
        return verified && remaining == nil
    }

    private static func bundleInfo(at app: URL) -> [String: Any]? {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let plistURL = contents.appendingPathComponent("Info.plist")
        // Do not let another bundle's metadata authorize this directory's replacement.
        var entry = stat()
        guard lstat(contents.path, &entry) == 0, (entry.st_mode & S_IFMT) == S_IFDIR,
              lstat(plistURL.path, &entry) == 0, (entry.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: plistURL) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private static func hasUnlinkedExecutablePath(in app: URL) -> Bool {
        // Match build.sh's ownership boundary, while allowing a missing executable to be repaired.
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        var entry = stat()
        if lstat(macOS.path, &entry) != 0 { return errno == ENOENT }
        guard (entry.st_mode & S_IFMT) == S_IFDIR else { return false }

        let executable = macOS.appendingPathComponent("DoorayBoard")
        if lstat(executable.path, &entry) != 0 { return errno == ENOENT }
        return (entry.st_mode & S_IFMT) != S_IFLNK
    }

    private func validateExecutable(in stagedApp: URL, executable: URL, plist: [String: Any]) throws(AppUpdateError) -> String {
        let workspace = stagedApp.deletingLastPathComponent().resolvingSymlinksInPath()
        let expectedPath = workspace.appendingPathComponent(stagedApp.lastPathComponent)
            .appendingPathComponent("Contents/MacOS/DoorayBoard").path
        guard (plist["CFBundleExecutable"] as? String) == "DoorayBoard",
              executable.resolvingSymlinksInPath().path == expectedPath,
              let bundle = Bundle(url: stagedApp),
              bundle.executableURL?.resolvingSymlinksInPath().path == expectedPath,
              let evidence = UpdateExecutableEvidence.token(at: executable) else {
            throw .installFailed("다운로드한 앱의 실행 파일이 없거나 실행할 수 없습니다. 기존 앱은 교체하지 않았습니다.")
        }

        let host = runProcess("/usr/bin/uname", arguments: ["-m"])
        let cpuType: cpu_type_t?
        switch host.stdout {
        case "arm64": cpuType = CPU_TYPE_ARM64
        case "x86_64": cpuType = CPU_TYPE_X86_64
        default: cpuType = nil
        }
        // Inspect the staged Mach-O without launching it or requiring developer tools.
        guard host.exitCode == 0, let cpuType,
              bundle.executableArchitectures?.contains(where: { $0.int32Value == cpuType }) == true else {
            throw .installFailed("다운로드한 앱이 이 Mac의 아키텍처에서 실행 가능한지 확인할 수 없습니다. 기존 앱은 교체하지 않았습니다.")
        }
        try Self.validateMinimumOS(plist: plist, architecture: host.stdout, executable: executable, cpuType: cpuType)
        return evidence
    }

    private static func validateMinimumOS(
        plist: [String: Any], architecture: String, executable: URL, cpuType: cpu_type_t
    ) throws(AppUpdateError) {
        let unknown = AppUpdateError.installFailed("다운로드한 앱이 요구하는 macOS 버전을 확인할 수 없습니다. 기존 앱은 교체하지 않았습니다.")
        func require(_ minimum: OperatingSystemVersion) throws(AppUpdateError) {
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(minimum) else {
                let version = "\(minimum.majorVersion).\(minimum.minorVersion).\(minimum.patchVersion)"
                throw .installFailed("다운로드한 앱은 macOS \(version) 이상이 필요합니다. 기존 앱은 교체하지 않았습니다.")
            }
        }

        func checkDeclaration(_ value: Any?) throws(AppUpdateError) {
            guard let value else { return }
            guard let string = value as? String else { throw unknown }
            let parts = string.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part -> Int? in
                guard part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return Int(part)
            }
            guard (1...3).contains(parts.count), numbers.count == parts.count else { throw unknown }
            try require(OperatingSystemVersion(
                majorVersion: numbers[0], minorVersion: numbers.count > 1 ? numbers[1] : 0,
                patchVersion: numbers.count > 2 ? numbers[2] : 0
            ))
        }

        try checkDeclaration(plist["LSMinimumSystemVersion"])
        if let value = plist["LSMinimumSystemVersionByArchitecture"] {
            guard let minimums = value as? [String: Any] else { throw unknown }
            try checkDeclaration(minimums[architecture])
        }

        // The app's declared minimum and the linker deployment target are
        // independent. Inspect the mapped host slices without launching the app.
        var minimum: UInt32?
        let status = macho_for_each_slice(executable.path) { slice, _, size, stop in
            let bytes = UnsafeRawBufferPointer(start: slice, count: size)
            guard size >= MemoryLayout<mach_header_64>.size,
                  slice.pointee.cputype == cpuType else { return }
            guard let target = minimumDeploymentTarget(in: bytes) else {
                minimum = nil
                stop.pointee = true
                return
            }
            minimum = max(minimum ?? 0, target)
        }
        guard status == 0, let minimum else { throw unknown }
        try require(OperatingSystemVersion(
            majorVersion: Int(minimum >> 16), minorVersion: Int((minimum >> 8) & 0xff),
            patchVersion: Int(minimum & 0xff)
        ))
    }

    private static func minimumDeploymentTarget(in bytes: UnsafeRawBufferPointer) -> UInt32? {
        let header = bytes.loadUnaligned(as: mach_header_64.self)
        var cursor = MemoryLayout<mach_header_64>.size
        guard header.magic == MH_MAGIC_64, header.filetype == MH_EXECUTE,
              Int(header.sizeofcmds) <= bytes.count - cursor else { return nil }

        let end = cursor + Int(header.sizeofcmds)
        var minimum: UInt32?
        for _ in 0..<header.ncmds {
            guard end - cursor >= MemoryLayout<load_command>.size else { return nil }
            let command = bytes.loadUnaligned(fromByteOffset: cursor, as: load_command.self)
            let size = Int(command.cmdsize)
            guard size >= MemoryLayout<load_command>.size, size <= end - cursor else { return nil }

            switch command.cmd {
            case UInt32(LC_BUILD_VERSION):
                guard size >= MemoryLayout<build_version_command>.size else { return nil }
                let version = bytes.loadUnaligned(fromByteOffset: cursor, as: build_version_command.self)
                guard version.platform == PLATFORM_MACOS else { return nil }
                minimum = max(minimum ?? 0, version.minos)
            case UInt32(LC_VERSION_MIN_MACOSX):
                guard size >= MemoryLayout<version_min_command>.size else { return nil }
                let version = bytes.loadUnaligned(fromByteOffset: cursor, as: version_min_command.self)
                minimum = max(minimum ?? 0, version.version)
            default:
                break
            }
            cursor += size
        }
        return minimum
    }

    private func transferSync(
        url: URL,
        timeout: TimeInterval,
        maxBytes: Int,
        destination: URL?
    ) -> Result<Data, AppUpdateError> {
        let timeout = max(timeout, requestTimeout)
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
    ) -> ProcessResult {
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
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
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
            let exited = exitSem.wait(timeout: .now() + 2.0) == .success
            _ = ioGroup.wait(timeout: .now() + 2.0)
            return ProcessResult(
                exitCode: -1, stdout: "", stderr: "프로세스 실행 시간 초과 (\(Int(timeout))초)",
                mayStillBeRunning: !exited
            )
        }
        _ = ioGroup.wait(timeout: .now() + 5.0)
        let collected = box.readAll()
        return ProcessResult(
            exitCode: proc.terminationStatus,
            stdout: String(decoding: collected.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: String(decoding: collected.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
