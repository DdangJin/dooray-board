import Foundation

// MARK: - Hybrid GitHub Releases Update Policy (Default A + Optional In-App B)

public struct SemanticVersion: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
    }

    public init?(parsing raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        if let plusIdx = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIdx])
        }
        var prereleaseTag: String?
        if let dashIdx = cleaned.firstIndex(of: "-") {
            let tag = String(cleaned[cleaned.index(after: dashIdx)...]).trimmingCharacters(in: .whitespaces)
            if !tag.isEmpty {
                prereleaseTag = tag
            }
            cleaned = String(cleaned[..<dashIdx])
        }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard !part.isEmpty, let n = Int(part), n >= 0 else { return nil }
            nums.append(n)
        }
        self.major = nums[0]
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
        self.prerelease = prereleaseTag
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.some(let lPre), .some(let rPre)):
            return lPre.localizedStandardCompare(rPre) == .orderedAscending
        case (.none, .none):
            return false
        }
    }
}

public struct AppReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: String
    public let releasePageURL: URL
    public let dmgDownloadURL: URL?
    public let dmgFilename: String?
    public let sha256SumsURL: URL?
    public let releaseNotes: String

    public init(
        tagName: String,
        version: String,
        releasePageURL: URL,
        dmgDownloadURL: URL? = nil,
        dmgFilename: String? = nil,
        sha256SumsURL: URL? = nil,
        releaseNotes: String = ""
    ) {
        self.tagName = tagName
        self.version = version
        self.releasePageURL = releasePageURL
        self.dmgDownloadURL = dmgDownloadURL
        self.dmgFilename = dmgFilename
        self.sha256SumsURL = sha256SumsURL
        self.releaseNotes = releaseNotes
    }
}

public struct AppUpdateInstallResult: Equatable, Sendable {
    public let installedVersion: String
    public let bundlePath: String
    public let bundleFileIdentity: String
    public let executableEvidence: String
    public let requiresRelaunch: Bool
    public let mayNeedTCCRegrant: Bool
    public let retainedWorkspacePath: String?

    public init(
        installedVersion: String,
        bundlePath: String,
        bundleFileIdentity: String,
        executableEvidence: String,
        requiresRelaunch: Bool = true,
        mayNeedTCCRegrant: Bool = true,
        retainedWorkspacePath: String? = nil
    ) {
        self.installedVersion = installedVersion
        self.bundlePath = bundlePath
        self.bundleFileIdentity = bundleFileIdentity
        self.executableEvidence = executableEvidence
        self.requiresRelaunch = requiresRelaunch
        self.mayNeedTCCRegrant = mayNeedTCCRegrant
        self.retainedWorkspacePath = retainedWorkspacePath
    }
}

public enum AppUpdateError: Error, Equatable, Sendable {
    case network(String)
    case invalidResponse
    case missingAsset
    case checksumMismatch
    case invalidSignature
    case notEligibleBundlePath
    case unwritableInstallDirectory
    case installFailed(String)

    public var userMessage: String {
        switch self {
        case .network(let detail):
            return "네트워크 오류: \(detail)"
        case .invalidResponse:
            return "릴리즈 메타데이터 또는 체크섬 형식이 올바르지 않습니다."
        case .missingAsset:
            return "DMG 또는 SHA256SUMS.txt 에셋을 찾을 수 없습니다."
        case .checksumMismatch:
            return "SHA-256 무결성 검증에 실패해 설치를 중단했습니다."
        case .invalidSignature:
            return "업데이트 앱 번들의 코드 서명 검증에 실패했습니다."
        case .notEligibleBundlePath:
            return "앱 내 업데이트를 하려면 디스크 이미지나 다른 위치가 아닌 /Applications 또는 ~/Applications에 설치한 앱을 실행하세요."
        case .unwritableInstallDirectory:
            return "앱이 설치된 폴더에 필요한 접근 권한이 부족해 앱 내 업데이트를 할 수 없습니다. 폴더에 접근할 수 있는지, 읽기 및 쓰기 권한이 있는지 확인하세요."
        case .installFailed(let detail):
            return "앱 교체에 실패했습니다: \(detail)"
        }
    }
}

public enum AppUpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedVersion: String)
    case updateAvailable(AppReleaseInfo)
    case installing(version: String)
    case restartRequired(AppUpdateInstallResult)
    case failed(String)
}

public enum AppUpdatePolicy {
    public static let defaultTrustedHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    public static func isNewer(remoteVersion: String, currentVersion: String) -> Bool {
        guard let remote = SemanticVersion(parsing: remoteVersion),
              let current = SemanticVersion(parsing: currentVersion) else {
            return false
        }
        return remote > current
    }

    public static func isTrustedGitHubURL(
        _ url: URL,
        allowedHosts: Set<String> = defaultTrustedHosts
    ) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedHosts.contains(host)
    }

    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadUrl: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadUrl = "browser_download_url"
            }
        }

        let tagName: String
        let htmlUrl: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
            case body
            case draft
            case prerelease
            case assets
        }
    }

    public enum ParseReleaseOutcome: Equatable, Sendable {
        case updateAvailable(AppReleaseInfo)
        case upToDate
        case invalidResponse
    }

    public static func parseLatestReleaseResult(
        _ data: Data,
        currentVersion: String,
        allowedHosts: Set<String> = defaultTrustedHosts,
        hostArchitecture: String? = nil
    ) -> ParseReleaseOutcome {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            return .invalidResponse
        }
        guard payload.draft != true, payload.prerelease != true else {
            return .upToDate
        }
        guard let remoteSemver = SemanticVersion(parsing: payload.tagName),
              let currentSemver = SemanticVersion(parsing: currentVersion) else {
            return .invalidResponse
        }
        guard remoteSemver > currentSemver else {
            return .upToDate
        }
        guard let pageURL = URL(string: payload.htmlUrl),
              isTrustedGitHubURL(pageURL, allowedHosts: allowedHosts) else {
            return .invalidResponse
        }

        let version = "\(remoteSemver.major).\(remoteSemver.minor).\(remoteSemver.patch)"
        let canonicalDmg = "DoorayBoard-\(version)-universal.dmg"
        let assets = (payload.assets ?? []).lazy.filter { isSafeAssetFilename($0.name) }
        let architecture = hostArchitecture ?? runningArchitecture
        var firstCompatibleDMG: (asset: GitHubReleasePayload.Asset, isNative: Bool)?
        var universalDMG: GitHubReleasePayload.Asset?
        var versionedNativeDMG: GitHubReleasePayload.Asset?
        for asset in assets {
            let name = asset.name.lowercased()
            guard name.hasSuffix(".dmg") else { continue }

            let suffix: String
            if name.hasSuffix("-universal.dmg") {
                suffix = "-universal.dmg"
            } else if name.hasSuffix("-arm64.dmg") {
                guard architecture == "arm64" else { continue }
                suffix = "-arm64.dmg"
            } else if name.hasSuffix("-x86_64.dmg") {
                guard architecture == "x86_64" else { continue }
                suffix = "-x86_64.dmg"
            } else {
                suffix = ".dmg"
            }

            let prefix = "doorayboard-"
            // Legacy filenames need not declare a version; the staged bundle
            // still has to match the release before the installed app is replaced.
            let declaredVersion = name.hasPrefix(prefix)
                ? SemanticVersion(parsing: String(asset.name.dropFirst(prefix.count).dropLast(suffix.count)))
                : nil
            if let declaredVersion, declaredVersion != remoteSemver { continue }

            let isNative = suffix != ".dmg" && suffix != "-universal.dmg"
            if firstCompatibleDMG == nil { firstCompatibleDMG = (asset, isNative) }
            if suffix == "-universal.dmg" {
                if asset.name == canonicalDmg {
                    universalDMG = asset
                    break
                }
                if universalDMG == nil { universalDMG = asset }
            } else if isNative, declaredVersion != nil, versionedNativeDMG == nil {
                versionedNativeDMG = asset
            }
        }
        func trustedURL(_ asset: GitHubReleasePayload.Asset?) -> URL? {
            guard let asset, let url = URL(string: asset.browserDownloadUrl),
                  isTrustedGitHubURL(url, allowedHosts: allowedHosts) else {
                return nil
            }
            return url
        }

        let sharedSumsURL = trustedURL(assets.first { $0.name == "SHA256SUMS.txt" })
        let fallbackNativeDMG = firstCompatibleDMG.flatMap { $0.isNative ? $0.asset : nil }
        let chosenDMG: GitHubReleasePayload.Asset?
        let sumsURL: URL?
        if let universalDMG {
            chosenDMG = universalDMG
            sumsURL = sharedSumsURL
        } else if sharedSumsURL != nil, let architecture,
                  let nativeDMG = versionedNativeDMG ?? fallbackNativeDMG,
                  let nativeSums = assets.first(where: { $0.name == "SHA256SUMS-\(architecture).txt" }) {
            // Mixed packages have separate manifests. Standalone native
            // releases without the shared manifest remain manual-only.
            chosenDMG = nativeDMG
            sumsURL = trustedURL(nativeSums)
        } else {
            chosenDMG = firstCompatibleDMG?.asset
            sumsURL = sharedSumsURL
        }
        let dmgURL = trustedURL(chosenDMG)

        return .updateAvailable(
            AppReleaseInfo(
                tagName: payload.tagName,
                version: version,
                releasePageURL: pageURL,
                dmgDownloadURL: dmgURL,
                dmgFilename: dmgURL == nil ? nil : chosenDMG?.name,
                sha256SumsURL: sumsURL,
                releaseNotes: payload.body ?? ""
            )
        )
    }

    private static var runningArchitecture: String? {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return nil
        #endif
    }

    public static func parseLatestReleaseJSON(
        _ data: Data,
        currentVersion: String,
        allowedHosts: Set<String> = defaultTrustedHosts
    ) -> AppReleaseInfo? {
        if case .updateAvailable(let info) = parseLatestReleaseResult(
            data,
            currentVersion: currentVersion,
            allowedHosts: allowedHosts
        ) {
            return info
        }
        return nil
    }

    public static func isSafeAssetFilename(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("."),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return false
        }
        return true
    }

    public static func parseExpectedSHA256(from sumsText: String, filename: String) -> String? {
        let lines = sumsText.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true) { $0 == " " || $0 == "\t" }
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            var listedFile = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if listedFile.hasPrefix("*") {
                listedFile.removeFirst()
            }
            if listedFile.hasPrefix("./") {
                listedFile.removeFirst(2)
            }
            guard listedFile == filename else { continue }
            guard hash.count == 64,
                  hash.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                continue
            }
            return hash
        }
        return nil
    }

    public static func inPlaceInstallRefusal(
        bundlePath: String,
        homeDirectory: String,
        canWriteToDirectory: (String) -> Bool
    ) -> AppUpdateError? {
        guard LoginItemPolicy.validateBundlePath(bundlePath, homeDirectory: homeDirectory).isEligible else {
            return .notEligibleBundlePath
        }
        let parent = URL(fileURLWithPath: bundlePath).deletingLastPathComponent().path
        return canWriteToDirectory(parent) ? nil : .unwritableInstallDirectory
    }

    public static func isAdHocSignature(codesignOutput: String) -> Bool {
        codesignOutput.contains("Signature=adhoc")
    }
}
