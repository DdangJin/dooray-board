#!/bin/bash
# Run on macOS: /bin/bash Tests/Fixtures/test-updater-bundle-version.sh
set -euo pipefail
case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -P -- "${script_path%/*}/../.."
repo=$PWD
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work/"
updater="$repo/Sources/DoorayBoardAdapters/GitHubReleaseUpdater.swift"
{
    cat <<'SWIFT'
import CryptoKit
import Foundation

private enum AppConstants {
    static let bundleID = "io.github.ddangjin.dooray-board"
}

private final class InstallFixture {
    let home: URL
    let artifact: URL
    let filename = "DoorayBoard-universal.dmg"
    let dmg = Data("synthetic DMG bytes".utf8)
    let allowedHosts: Set<String> = ["fixture.example.invalid"]
    let currentVersion = "1.15.0"
    var bundlePath: String { home.appendingPathComponent("Applications/DoorayBoard.app").path }
    var canInstallInPlace: Bool {
        AppUpdatePolicy.canInstallInPlace(bundlePath: bundlePath, homeDirectory: home.path)
    }

    // No production logger or subprocesses are configured for the extracted methods.
    struct UnusedLogger {
        enum Level { case error }
        enum Field: ExpressibleByStringLiteral {
            case bool(Bool), string(String)
            init(stringLiteral value: String) { self = .string(value) }
        }
        func log(_ category: String, _ event: String, level: Level? = nil, fields: [String: Field]) {
            preconditionFailure("No logger is configured")
        }
    }
    let logger: UnusedLogger? = nil

    init(root: URL) {
        home = root.appendingPathComponent("home")
        artifact = root.appendingPathComponent("artifact/DoorayBoard.app")
    }

    func install(release: AppReleaseInfo) -> Result<AppUpdateInstallResult, AppUpdateError> {
        performInstallSync(release: release)
    }

    private func transferSync(url: URL, timeout: TimeInterval, maxBytes: Int, destination: URL?) -> Result<Data, AppUpdateError> {
        precondition(url.host == "fixture.example.invalid")
        switch (url.lastPathComponent, destination) {
        case ("SHA256SUMS.txt", nil):
            let hash = SHA256.hash(data: dmg).map { String(format: "%02x", $0) }.joined()
            return .success(Data("\(hash)  \(filename)\n".utf8))
        case (filename, let target?):
            precondition(isFixturePath(target.path))
            do { try dmg.write(to: target) } catch { return .failure(.installFailed(error.localizedDescription)) }
            return .success(Data())
        default:
            preconditionFailure("Unexpected synthetic transfer")
        }
    }

    private func isFixturePath(_ path: String) -> Bool {
        let root = home.deletingLastPathComponent().resolvingSymlinksInPath().path
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(root + "/")
    }

    private func runProcess(_ executable: String, arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        for path in arguments where path.hasPrefix("/") { precondition(isFixturePath(path)) }
        do {
            switch (executable, arguments.first) {
            case ("/usr/bin/hdiutil", "attach"):
                let mount = URL(fileURLWithPath: arguments[4])
                try FileManager.default.copyItem(at: artifact, to: mount.appendingPathComponent("DoorayBoard.app"))
            case ("/usr/bin/hdiutil", "detach"), ("/usr/bin/codesign", "--verify"), ("/usr/bin/xattr", "-dr"):
                break
            case ("/usr/bin/codesign", "-dv"):
                return (0, "", "Signature=adhoc")
            case ("/usr/bin/ditto", _):
                try FileManager.default.copyItem(atPath: arguments[0], toPath: arguments[1])
            default:
                preconditionFailure("Unexpected subprocess request: \(executable)")
            }
        } catch { return (1, "", error.localizedDescription) }
        return (0, "", "")
    }
SWIFT
    # Extract the install and digest methods. Rebind only the scratch-directory
    # parent because Foundation may not honor TMPDIR for temporaryDirectory.
    awk '/public static let max(Checksums|DMG)Bytes/ { print }
         /private func performInstallSync\(/ { copy = 1 }
         /private func transferSync\(/ { copy = 0 }
         /private func downloadFileSync\(/ { copy = 1 }
         /private func runProcess\(/ { copy = 0 }
         copy { sub(/fm[.]temporaryDirectory/, "home.deletingLastPathComponent()"); print }' "$updater"
    cat <<'SWIFT'
}

private func plistURL(_ app: URL) -> URL { app.appendingPathComponent("Contents/Info.plist") }

private func writeBundle(_ app: URL, version: String, buildVersion: String? = nil, identifier: String = AppConstants.bundleID) throws {
    let plist = plistURL(app)
    try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(fromPropertyList: [
        "CFBundleIdentifier": identifier,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": buildVersion ?? version,
    ], format: .xml, options: 0)
    try data.write(to: plist)
}

private func bundleVersion(_ app: URL) throws -> String {
    let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL(app)), options: [], format: nil)
    return (object as? [String: String])?["CFBundleShortVersionString"] ?? "(missing)"
}

private let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
private let fixture = InstallFixture(root: root)
private let target = URL(fileURLWithPath: fixture.bundlePath)
private let releasePage = URL(string: "https://fixture.example.invalid/release")!
private let payloadVersion = "1.16.0"
private let advertisedVersion = "1.17.0"

@MainActor private func release(_ version: String) -> AppReleaseInfo {
    AppReleaseInfo(tagName: "v\(version)", version: version, releasePageURL: releasePage,
                   dmgDownloadURL: releasePage.appendingPathComponent(fixture.filename), dmgFilename: fixture.filename,
                   sha256SumsURL: releasePage.appendingPathComponent("SHA256SUMS.txt"))
}

try writeBundle(fixture.artifact, version: payloadVersion)
try writeBundle(target, version: fixture.currentVersion)
let control = fixture.install(release: release(payloadVersion))
let controlVersion = try bundleVersion(target)
guard case .success(let result) = control, result.installedVersion == payloadVersion, controlVersion == payloadVersion else {
    print("Matching-label control failed: \(control); bundle \(controlVersion)")
    exit(2)
}
print("Matching-label control: reported \(payloadVersion); installed bundle \(controlVersion)")

for (name, version, buildVersion, identifier) in [
    ("release label", payloadVersion, payloadVersion, AppConstants.bundleID),
    ("build version", advertisedVersion, payloadVersion, AppConstants.bundleID),
    ("identifier", advertisedVersion, advertisedVersion, "invalid.fixture.other-app"),
] {
    try writeBundle(fixture.artifact, version: version, buildVersion: buildVersion, identifier: identifier)
    try writeBundle(target, version: fixture.currentVersion)
    let mismatched = fixture.install(release: release(advertisedVersion))
    let actualVersion = try bundleVersion(target)
    guard case .failure(.installFailed) = mismatched, actualVersion == fixture.currentVersion else {
        print("Assertion failed (\(name)): expected rejection and bundle \(fixture.currentVersion); actual \(mismatched); bundle \(actualVersion)")
        exit(1)
    }
    print("Mismatched \(name) rejected; original bundle preserved")
}
SWIFT
} > "$work/main.swift"
core="$repo/Sources/DoorayBoardCore"
swiftc -swift-version 6 -warnings-as-errors -module-cache-path "$work/modules" \
    "$work/main.swift" "$core/AppUpdatePolicy.swift" "$core/LoginItemPolicy.swift" \
    "$repo/Sources/DoorayBoardAdapters/UpdateBundleSwap.swift" -o "$work/probe"
"$work/probe" "$work"
