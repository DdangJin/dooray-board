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
# These Mach-O fixtures are inspected, never executed or signed.
printf 'int main(void) { return 0; }\n' > "$work/executable.c"
clang -arch arm64 -mmacosx-version-min=14.0 -Wl,-no_adhoc_codesign "$work/executable.c" -o "$work/arm64"
clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 -Wl,-no_adhoc_codesign "$work/executable.c" -o "$work/universal"
clang -arch x86_64 -mmacosx-version-min=99.1 -Wl,-no_adhoc_codesign "$work/executable.c" -o "$work/future-x86_64"
lipo -create "$work/arm64" "$work/future-x86_64" -output "$work/mixed-minimum"
updater="$repo/Sources/DoorayBoardAdapters/GitHubReleaseUpdater.swift"
{
    cat <<'SWIFT'
import CryptoKit
import Darwin
import Foundation
import MachO
import MachO.dyld.utils

private enum AppConstants {
    static let bundleID = "io.github.ddangjin.dooray-board"
}

private final class InstallFixture {
    let home: URL
    let artifact: URL
    var filename = "DoorayBoard-universal.dmg"
    var sharedChecksumFilename: String?
    var nativeChecksum: String?
    var hostArchitecture = "x86_64"
    let dmg = Data("synthetic DMG bytes".utf8)
    let allowedHosts: Set<String> = ["fixture.example.invalid"]
    let currentVersion = "1.15.0"
    var duringManifestDownload: (() throws -> Void)?
    var afterCopy: (() throws -> Void)?
    var duringQuarantineRemoval: ((URL) throws -> Void)?
    enum AttachFailure: CaseIterable {
        case beforeAttachment, partial, timeout, stillAttaching, unknown, busy, stillAttached
    }
    var attachFailure: AttachFailure?
    enum CopyFailure: CaseIterable { case exited, stillCopying }
    var copyFailure: CopyFailure?
    var attemptedStaging: URL?
    var attemptedMount: URL?
    var attemptedImage: URL?
    var attached = false
    var detachFailureMount: URL?
    var failDetach = false
    var failSignature = false
    var bundlePath: String { home.appendingPathComponent("Applications/DoorayBoard.app").path }
    var inPlaceInstallRefusal: AppUpdateError? {
        AppUpdatePolicy.inPlaceInstallRefusal(bundlePath: bundlePath, homeDirectory: home.path,
                                             canWriteToDirectory: UpdateBundleSwap.canInstall)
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
        case (let manifest, nil) where manifest == "SHA256SUMS.txt" || manifest == nativeChecksum:
            do { try duringManifestDownload?() } catch { return .failure(.installFailed(error.localizedDescription)) }
            let hash = SHA256.hash(data: dmg).map { String(format: "%02x", $0) }.joined()
            let listedFilename = manifest == "SHA256SUMS.txt" ? sharedChecksumFilename ?? filename : filename
            return .success(Data("\(hash)  \(listedFilename)\n".utf8))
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

    private func runProcess(_ executable: String, arguments: [String]) -> ProcessResult {
        for path in arguments where path.hasPrefix("/") && path != "/dev/disk9000" {
            precondition(isFixturePath(path))
        }
        do {
            switch (executable, arguments.first) {
            case ("/usr/bin/hdiutil", "attach"):
                let mount = URL(fileURLWithPath: arguments[4])
                attemptedMount = mount
                attemptedImage = URL(fileURLWithPath: arguments[5])
                if attachFailure == .beforeAttachment {
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "fixture attach rejected")
                }
                attached = true
                if let attachFailure {
                    // A device may be attached before its volume is mounted.
                    let timedOut = attachFailure == .timeout || attachFailure == .stillAttaching
                    return ProcessResult(
                        exitCode: timedOut ? -1 : 1, stdout: "",
                        stderr: timedOut ? "fixture timed out" : "fixture attach failed",
                        mayStillBeRunning: attachFailure == .stillAttaching
                    )
                }
                try FileManager.default.copyItem(at: artifact, to: mount.appendingPathComponent("DoorayBoard.app"))
            case ("/usr/bin/hdiutil", "info"):
                precondition(arguments == ["info", "-plist"])
                precondition(attachFailure != .stillAttaching, "Inventory is not authoritative while attach still runs")
                if attachFailure == .unknown {
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "fixture inventory unavailable")
                }
                var images: [[String: Any]] = [
                    ["image-path": home.appendingPathComponent("unrelated.dmg").path,
                     "system-entities": [["dev-entry": "/dev/disk9001"]]],
                ]
                if attached {
                    images.append(["image-path": attemptedImage!.path,
                                   "system-entities": [["dev-entry": "/dev/disk9000"]]])
                }
                let plist = try PropertyListSerialization.data(fromPropertyList: ["images": images], format: .xml, options: 0)
                return ProcessResult(exitCode: 0, stdout: String(decoding: plist, as: UTF8.self), stderr: "")
            case ("/usr/bin/hdiutil", "detach"):
                precondition(attached)
                precondition(arguments[1] == (attachFailure == nil ? attemptedMount!.path : "/dev/disk9000"))
                if failDetach || attachFailure == .busy {
                    detachFailureMount = attemptedMount
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "fixture busy")
                }
                if attachFailure != .stillAttached { attached = false }
            case ("/usr/bin/codesign", "--verify"):
                if failSignature {
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "fixture invalid signature")
                }
            case ("/usr/bin/xattr", "-dr"):
                try duringQuarantineRemoval?(URL(fileURLWithPath: arguments[2]))
            case ("/usr/bin/codesign", "-dv"):
                return ProcessResult(exitCode: 0, stdout: "", stderr: "Signature=adhoc")
            case ("/usr/bin/uname", "-m"):
                return ProcessResult(exitCode: 0, stdout: hostArchitecture, stderr: "")
            case ("/usr/bin/ditto", _):
                let staging = URL(fileURLWithPath: arguments[1])
                attemptedStaging = staging
                if let copyFailure {
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                    try Data("partially copied".utf8).write(to: staging.appendingPathComponent("partial"))
                    return ProcessResult(exitCode: -1, stdout: "", stderr: "fixture copy timed out",
                                         mayStillBeRunning: copyFailure == .stillCopying)
                }
                try FileManager.default.copyItem(atPath: arguments[0], toPath: arguments[1])
                try afterCopy?()
            default:
                preconditionFailure("Unexpected subprocess request: \(executable)")
            }
        } catch { return ProcessResult(exitCode: 1, stdout: "", stderr: error.localizedDescription) }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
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

private func executableURL(_ app: URL) -> URL { app.appendingPathComponent("Contents/MacOS/DoorayBoard") }

private func writeBundle(
    _ app: URL, version: String, buildVersion: String? = nil,
    identifier: String = AppConstants.bundleID, minimumOS: String? = nil,
    minimumOSByArchitecture: [String: String]? = nil
) throws {
    let plist = plistURL(app)
    try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
    var fields: [String: Any] = [
        "CFBundleIdentifier": identifier,
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "DoorayBoard",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": buildVersion ?? version,
    ]
    fields["LSMinimumSystemVersion"] = minimumOS
    fields["LSMinimumSystemVersionByArchitecture"] = minimumOSByArchitecture
    let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
    try data.write(to: plist)
    let executable = executableURL(app)
    let fm = FileManager.default
    try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !fm.fileExists(atPath: executable.path) {
        try fm.copyItem(at: root.appendingPathComponent("universal"), to: executable)
    }
}

private func bundleField(_ app: URL, _ key: String = "CFBundleShortVersionString") throws -> String {
    let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL(app)), options: [], format: nil)
    return (object as? [String: Any])?[key] as? String ?? "(missing)"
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
let controlVersion = try bundleField(target)
guard case .success(let result) = control, result.installedVersion == payloadVersion, controlVersion == payloadVersion,
      result.retainedWorkspacePath == nil else {
    print("Matching-label control failed: \(control); bundle \(controlVersion)")
    exit(2)
}
print("Matching-label control: reported \(payloadVersion); installed bundle \(controlVersion)")

var regressionFailures = 0
@MainActor private func expect(_ condition: Bool, _ diagnostic: String) {
    if !condition {
        regressionFailures += 1
        print("Assertion failed: \(diagnostic)")
    }
}

do {
    let fm = FileManager.default
    let parent = target.deletingLastPathComponent()
    let protectedSubpath = "Contents/MacOS"
    let protectedDirectory = target.appendingPathComponent(protectedSubpath)
    try writeBundle(target, version: fixture.currentVersion)
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: protectedDirectory.path)
    let installed = fixture.install(release: release(payloadVersion))
    let workspaces = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix(".DoorayBoard.update.") }
    defer {
        for directory in [target] + workspaces.map({ $0.appendingPathComponent("DoorayBoard.app") }) {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent(protectedSubpath).path)
        }
        for workspace in workspaces { try? fm.removeItem(at: workspace) }
    }
    let version = try bundleField(target)
    expect(version == payloadVersion, "cleanup failure should not change the installed version")
    if case .success(let result) = installed {
        expect(result.requiresRelaunch && result.bundlePath == target.path, "cleanup warning should retain the restart target")
        var entry = stat()
        expect(lstat(target.path, &entry) == 0, "the restart target should exist")
        expect(result.bundleFileIdentity == "\(entry.st_dev):\(entry.st_ino):\(entry.st_birthtimespec.tv_sec)",
               "restart must remember the published bundle, not the retained old bundle")
        let executable = executableURL(target)
        expect(lstat(executable.path, &entry) == 0, "the published executable should exist")
        let hash = SHA256.hash(data: try Data(contentsOf: executable)).map { String(format: "%02x", $0) }.joined()
        expect(result.executableEvidence == "\(entry.st_dev):\(entry.st_ino):\(entry.st_birthtimespec.tv_sec):\(hash)",
               "restart must remember the validated bytes and identity of the executable actually published")
        let retainedPath = result.retainedWorkspacePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        expect(workspaces.count == 1 && retainedPath == workspaces.first?.resolvingSymlinksInPath().path,
               "installation should report the actual retained directory (reported \(retainedPath ?? "none"), found \(workspaces.map(\.path)))")
    } else {
        expect(false, "cleanup failure should not fail the installation")
    }
}

do {
    try writeBundle(target, version: fixture.currentVersion)
    fixture.duringQuarantineRemoval = { staged in
        let writer = try FileHandle(forWritingTo: executableURL(staged))
        defer { try! writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([0]))
    }
    defer { fixture.duringQuarantineRemoval = nil }
    let outcome = fixture.install(release: release(payloadVersion))
    if case .failure(.installFailed) = outcome {
        expect(try bundleField(target) == fixture.currentVersion, "staging change must preserve the running installation")
    } else {
        expect(false, "must not publish executable bytes changed after validation")
    }
}

let foreignID = "invalid.fixture.other-app"
for (name, version, identifier) in [
    ("newer app", advertisedVersion, AppConstants.bundleID),
    ("same version", payloadVersion, AppConstants.bundleID),
    ("foreign bundle", "1.14.0", foreignID),
    ("unreadable version", "unknown", AppConstants.bundleID),
] {
    try writeBundle(target, version: fixture.currentVersion)
    // Synthetic concurrent publisher changes the destination after preparation,
    // before the updater may replace it.
    fixture.afterCopy = { try writeBundle(target, version: version, identifier: identifier) }
    let outcome = fixture.install(release: release(payloadVersion))
    let actualVersion = try bundleField(target)
    let actualID = try bundleField(target, "CFBundleIdentifier")
    if case .failure(.installFailed) = outcome {
        expect(actualVersion == version && actualID == identifier, "\(name) not preserved")
    } else {
        expect(false, "\(name) was not rejected: \(outcome)")
    }
}
fixture.afterCopy = nil

try FileManager.default.removeItem(at: target)
let linkedApp = root.appendingPathComponent("linked.app")
try writeBundle(linkedApp, version: fixture.currentVersion)
try FileManager.default.createSymbolicLink(at: target, withDestinationURL: linkedApp)
let linked = fixture.install(release: release(payloadVersion))
if case .failure(.installFailed) = linked {
    let linkDestination = try FileManager.default.destinationOfSymbolicLink(atPath: target.path)
    expect(linkDestination == linkedApp.path, "destination link changed")
} else {
    expect(false, "a symlink to a DoorayBoard bundle was not rejected: \(linked)")
}

try FileManager.default.removeItem(at: target)

let files = FileManager.default
let backupPlist = try Data(contentsOf: plistURL(linkedApp))
for (relativePath, identifier) in [
    ("Contents/Info.plist", foreignID),
    ("Contents", foreignID),
    ("Contents/MacOS", AppConstants.bundleID),
    ("Contents/MacOS/DoorayBoard", AppConstants.bundleID),
] {
    try writeBundle(target, version: fixture.currentVersion)
    let marker = target.appendingPathComponent("unrelated-data")
    let markerData = Data("preserve this directory".utf8)
    let entry = target.appendingPathComponent(relativePath)
    let backupEntry = linkedApp.appendingPathComponent(relativePath)
    fixture.afterCopy = {
        // Change the original directory in place so its identity still matches
        // and validation must reject the link in the modified contents.
        try writeBundle(target, version: fixture.currentVersion, identifier: identifier)
        try markerData.write(to: marker)
        try files.removeItem(at: entry)
        try files.createSymbolicLink(at: entry, withDestinationURL: backupEntry)
    }

    let outcome = fixture.install(release: release(payloadVersion))
    if case .failure(.installFailed) = outcome {
        let preservedData = try? Data(contentsOf: marker)
        let preservedLink = try? files.destinationOfSymbolicLink(atPath: entry.path)
        expect(preservedData == markerData && preservedLink == backupEntry.path,
               "\(relativePath): replacement directory was not preserved")
    } else {
        expect(false, "\(relativePath): linked installed entry accepted; replacement marker still exists: \(files.fileExists(atPath: marker.path))")
    }
    let backupData = try Data(contentsOf: plistURL(linkedApp))
    expect(backupData == backupPlist, "\(relativePath): independent backup was changed")
    try files.removeItem(at: target)
}
fixture.afterCopy = nil

try writeBundle(target, version: fixture.currentVersion)
try files.removeItem(at: executableURL(target))
let repaired = fixture.install(release: release(payloadVersion))
if case .success = repaired {
    let installed = try bundleField(target)
    expect(installed == payloadVersion, "an installation with a missing executable was not repaired")
} else {
    expect(false, "an installation with a missing executable could not be updated: \(repaired)")
}
try files.removeItem(at: target)
let missing = fixture.install(release: release(payloadVersion))
if case .success = missing {
    let installed = try bundleField(target)
    expect(installed == payloadVersion, "missing-destination recovery did not install the prepared version")
} else {
    expect(false, "missing-destination recovery failed: \(missing)")
}

do {
    let fm = FileManager.default
    let markerData = Data("a different installation".utf8)
    let marker = target.appendingPathComponent("replacement-marker")
    let moved = root.appendingPathComponent("Moved.app")
    enum DestinationChange: CaseIterable { case removed, replaced, arrived }

    for duringDownload in [true, false] {
        for change in DestinationChange.allCases {
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            if change != .arrived { try writeBundle(target, version: fixture.currentVersion) }
            let mutate = {
                if change != .arrived { try fm.moveItem(at: target, to: moved) }
                if change != .removed {
                    try writeBundle(target, version: fixture.currentVersion)
                    try markerData.write(to: marker)
                }
            }
            if duringDownload { fixture.duringManifestDownload = mutate }
            else { fixture.afterCopy = mutate }

            let outcome = fixture.install(release: release(payloadVersion))
            fixture.duringManifestDownload = nil
            fixture.afterCopy = nil
            let phase = duringDownload ? "download" : "staging"
            if case .failure(.installFailed(let detail)) = outcome {
                expect(detail.contains("설치 경로의 항목이 바뀌어"), "\(change) during \(phase): expected destination conflict; got \(detail)")
            } else {
                expect(false, "\(change) during \(phase): destination change was not rejected")
            }
            if change == .removed {
                expect(!fm.fileExists(atPath: target.path), "removed during \(phase): destination was recreated")
            } else {
                let data = try? Data(contentsOf: marker)
                let version = try? bundleField(target)
                expect(data == markerData && version == fixture.currentVersion,
                       "\(change) during \(phase): different installation was not preserved")
            }
            if change != .arrived {
                let version = try bundleField(moved)
                expect(version == fixture.currentVersion, "\(change) during \(phase): moved installation was not preserved")
                try fm.removeItem(at: moved)
            }
        }
    }
}

fixture.failDetach = true
for failSignature in [false, true] {
    try writeBundle(target, version: fixture.currentVersion)
    fixture.failSignature = failSignature
    let outcome = fixture.install(release: release(payloadVersion))
    let installed = try bundleField(target)
    let mount = fixture.detachFailureMount!
    expect(installed == fixture.currentVersion, "destination changed despite failed detach (\(failSignature))")
    expect(FileManager.default.fileExists(atPath: mount.appendingPathComponent("DoorayBoard.app").path),
           "cleanup removed the simulated mounted bundle (\(failSignature))")
    if case .failure(.installFailed(let detail)) = outcome {
        expect(detail.contains(mount.path), "detach failure lacks the mount path for recovery: \(detail)")
    } else {
        expect(false, "failed detach did not report recovery guidance: \(outcome)")
    }
}
fixture.failSignature = false
fixture.failDetach = false

for mode in InstallFixture.AttachFailure.allCases {
    try writeBundle(target, version: fixture.currentVersion)
    fixture.attached = false
    fixture.attachFailure = mode
    let outcome = fixture.install(release: release(payloadVersion))
    let installed = try bundleField(target)
    let mount = fixture.attemptedMount!
    let scratch = mount.deletingLastPathComponent()
    expect(installed == fixture.currentVersion, "destination changed after \(mode) attach failure")
    let needsRecovery = mode == .stillAttaching || mode == .unknown || mode == .busy || mode == .stillAttached
    expect(fixture.attached == needsRecovery, "\(mode) did not resolve the simulated attachment")
    expect(files.fileExists(atPath: scratch.path) == needsRecovery, "\(mode) did not clean or preserve scratch safely")
    if needsRecovery {
        expect(files.fileExists(atPath: fixture.attemptedImage!.path), "\(mode) removed the backing image")
    }
    if case .failure(.installFailed(let detail)) = outcome {
        expect(detail.contains(scratch.path) == needsRecovery, "\(mode) gave incorrect recovery guidance: \(detail)")
    } else {
        expect(false, "\(mode) did not fail the update: \(outcome)")
    }
}
fixture.attachFailure = nil

for mode in InstallFixture.CopyFailure.allCases {
    try writeBundle(target, version: fixture.currentVersion)
    let originalPlist = try Data(contentsOf: plistURL(target))
    let originalExecutable = UpdateExecutableEvidence.token(at: executableURL(target))
    fixture.copyFailure = mode
    let outcome = fixture.install(release: release(payloadVersion))
    let mount = fixture.attemptedMount!
    let image = fixture.attemptedImage!
    let scratch = mount.deletingLastPathComponent()
    let staging = fixture.attemptedStaging!
    let workspace = staging.deletingLastPathComponent()
    let needsRecovery = mode == .stillCopying
    expect(try Data(contentsOf: plistURL(target)) == originalPlist &&
           UpdateExecutableEvidence.token(at: executableURL(target)) == originalExecutable,
           "\(mode): copy failure modified the installed app")
    expect(fixture.attached == needsRecovery, "\(mode): copy failure handled the attachment unsafely")
    expect(files.fileExists(atPath: scratch.path) == needsRecovery &&
           files.fileExists(atPath: image.path) == needsRecovery &&
           files.fileExists(atPath: mount.appendingPathComponent("DoorayBoard.app").path) == needsRecovery,
           "\(mode): copy failure did not clean or preserve the source safely")
    expect(files.fileExists(atPath: workspace.path) == needsRecovery &&
           files.fileExists(atPath: staging.appendingPathComponent("partial").path) == needsRecovery,
           "\(mode): copy failure did not clean or preserve partial staging safely")
    if case .failure(.installFailed(let detail)) = outcome {
        expect(detail.contains("fixture copy timed out"), "\(mode): copy failure lost its cause")
        expect(detail.contains(image.path) == needsRecovery &&
               detail.contains(scratch.path) == needsRecovery &&
               detail.contains(workspace.path) == needsRecovery,
               "\(mode): copy failure gave incorrect recovery paths")
    } else {
        expect(false, "\(mode): copy failure did not fail the update: \(outcome)")
    }
}
fixture.copyFailure = nil

for (name, version, buildVersion, identifier) in [
    ("release label", payloadVersion, payloadVersion, AppConstants.bundleID),
    ("build version", advertisedVersion, payloadVersion, AppConstants.bundleID),
    ("identifier", advertisedVersion, advertisedVersion, "invalid.fixture.other-app"),
] {
    try writeBundle(fixture.artifact, version: version, buildVersion: buildVersion, identifier: identifier)
    try writeBundle(target, version: fixture.currentVersion)
    let mismatched = fixture.install(release: release(advertisedVersion))
    let actualVersion = try bundleField(target)
    guard case .failure(.installFailed) = mismatched, actualVersion == fixture.currentVersion else {
        print("Assertion failed (\(name)): expected rejection and bundle \(fixture.currentVersion); actual \(mismatched); bundle \(actualVersion)")
        exit(1)
    }
    print("Mismatched \(name) rejected; original bundle preserved")
}
print("Publication ownership and failed-detach recovery verified")

let armDMG = "DoorayBoard-\(advertisedVersion)-arm64.dmg"
fixture.filename = armDMG
let fallbackAsset = releasePage.appendingPathComponent(armDMG)
let prefixedArmDMG = "DoorayBoard-v\(advertisedVersion)-arm64.dmg"
let prefixedIntelDMG = "DoorayBoard-V\(advertisedVersion)-x86_64.dmg"
let prefixedOldArmDMG = "DoorayBoard-v\(payloadVersion)-arm64.dmg"
let intelDMG = "DoorayBoard-\(advertisedVersion)-x86_64.dmg"
let legacyArmDMG = "DoorayBoard-arm64.dmg"
let legacyIntelDMG = "DoorayBoard-x86_64.dmg"
let universalDMG = "DoorayBoard-\(advertisedVersion)-universal.dmg"
let oldUniversalDMG = "DoorayBoard-\(payloadVersion)-universal.dmg"
let oldArmDMG = "DoorayBoard-\(payloadVersion)-arm64.dmg"
let legacyUniversalDMG = "DoorayBoard-universal.dmg"
let legacyDMG = "DoorayBoard.dmg"
let checksum = "SHA256SUMS.txt"
let armChecksum = "SHA256SUMS-arm64.txt"
let intelChecksum = "SHA256SUMS-x86_64.txt"

@MainActor private func metadataFor(_ filenames: [String]) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "tag_name": "v\(advertisedVersion)",
        "html_url": releasePage.absoluteString,
        "assets": filenames.map { name in
            ["name": name, "browser_download_url": releasePage.appendingPathComponent(name).absoluteString]
        },
    ])
}

#if arch(arm64)
let incompatibleNativeDMG = intelDMG
#elseif arch(x86_64)
let incompatibleNativeDMG = fixture.filename
#endif
let metadataCases: [(String?, [String], String?, String?)] = [
    (nil, [incompatibleNativeDMG, checksum], nil, checksum),
    ("x86_64", [fixture.filename, checksum], nil, checksum),
    ("x86_64", [fixture.filename, intelDMG, checksum], intelDMG, checksum),
    ("x86_64", [fixture.filename, legacyUniversalDMG, universalDMG, checksum], universalDMG, checksum),
    ("x86_64", [fixture.filename, legacyUniversalDMG, checksum], legacyUniversalDMG, checksum),
    ("x86_64", [fixture.filename, legacyDMG, checksum], legacyDMG, checksum),
    ("arm64", [oldUniversalDMG, fixture.filename, checksum], fixture.filename, checksum),
    ("arm64", [fixture.filename, oldUniversalDMG, checksum], fixture.filename, checksum),
    ("arm64", [oldUniversalDMG, oldArmDMG, fixture.filename, universalDMG, checksum], universalDMG, checksum),
    ("arm64", [oldArmDMG, fixture.filename, checksum], fixture.filename, checksum),
    ("arm64", [oldUniversalDMG, oldArmDMG, intelDMG, checksum], nil, checksum),
    ("x86_64", [oldUniversalDMG, fixture.filename, intelDMG, checksum], intelDMG, checksum),
    ("x86_64", [oldUniversalDMG, legacyUniversalDMG, checksum], legacyUniversalDMG, checksum),
    ("arm64", [fixture.filename, checksum], fixture.filename, checksum),
    ("arm64", [fixture.filename, armChecksum], fixture.filename, nil),
    ("arm64", [oldUniversalDMG, fixture.filename, armChecksum], fixture.filename, nil),
    ("x86_64", [oldUniversalDMG, intelDMG, intelChecksum], intelDMG, nil),
    ("arm64", [oldUniversalDMG, fixture.filename, intelChecksum], fixture.filename, nil),
    ("arm64", [oldUniversalDMG, oldArmDMG, intelDMG, checksum, armChecksum, intelChecksum], nil, checksum),
    ("arm64", [oldUniversalDMG, fixture.filename, checksum, intelChecksum], fixture.filename, checksum),
    ("arm64", [oldUniversalDMG, fixture.filename, checksum, armChecksum], fixture.filename, armChecksum),
    ("x86_64", [intelChecksum, intelDMG, checksum, oldUniversalDMG, armChecksum], intelDMG, intelChecksum),
    ("arm64", [oldUniversalDMG, legacyDMG, fixture.filename, checksum, armChecksum], fixture.filename, armChecksum),
    ("arm64", [fixture.filename, armChecksum, universalDMG, checksum], universalDMG, checksum),
    ("arm64", [oldUniversalDMG, legacyDMG, prefixedArmDMG, checksum, armChecksum], prefixedArmDMG, armChecksum),
    ("x86_64", [prefixedArmDMG, prefixedIntelDMG, checksum, armChecksum, intelChecksum], prefixedIntelDMG, intelChecksum),
    ("x86_64", [prefixedArmDMG, checksum, armChecksum, intelChecksum], nil, checksum),
    ("arm64", [prefixedOldArmDMG, checksum, armChecksum], nil, checksum),
    ("arm64", [prefixedArmDMG, armChecksum], prefixedArmDMG, nil),
    ("arm64", [prefixedArmDMG, checksum, intelChecksum], prefixedArmDMG, checksum),
    ("arm64", [oldUniversalDMG, legacyArmDMG, checksum, armChecksum], legacyArmDMG, armChecksum),
    ("x86_64", [legacyArmDMG, legacyIntelDMG, checksum, armChecksum, intelChecksum], legacyIntelDMG, intelChecksum),
    ("x86_64", [legacyArmDMG, checksum, armChecksum, intelChecksum], nil, checksum),
    ("arm64", [legacyArmDMG, armChecksum], legacyArmDMG, nil),
    ("arm64", [legacyArmDMG, checksum], legacyArmDMG, checksum),
    ("arm64", [legacyArmDMG, checksum, intelChecksum], legacyArmDMG, checksum),
    ("arm64", [legacyDMG, legacyArmDMG, checksum, armChecksum], legacyDMG, checksum),
    ("arm64", [legacyArmDMG, armDMG, checksum, armChecksum], armDMG, armChecksum),
    ("arm64", [legacyArmDMG, universalDMG, checksum, armChecksum], universalDMG, checksum),
]
for (architecture, filenames, expectedDMG, expectedChecksum) in metadataCases {
    let host = architecture ?? "running architecture"
    guard case .updateAvailable(let selected) = AppUpdatePolicy.parseLatestReleaseResult(
        try metadataFor(filenames), currentVersion: fixture.currentVersion, allowedHosts: fixture.allowedHosts,
        hostArchitecture: architecture
    ) else {
        expect(false, "\(host) with \(filenames): release and manual page must stay available")
        continue
    }
    expect(selected.releasePageURL == releasePage, "\(host) with \(filenames): manual page was lost")
    expect(selected.dmgFilename == expectedDMG && selected.dmgDownloadURL == expectedDMG.map {
        releasePage.appendingPathComponent($0)
    }, "\(host) with \(filenames): expected \(expectedDMG ?? "no DMG"), got \(selected.dmgFilename ?? "none")")
    expect(selected.sha256SumsURL == expectedChecksum.map {
        releasePage.appendingPathComponent($0)
    }, "\(host) with \(filenames): unexpected in-app checksum selection")
}
print("Checked \(metadataCases.count) release metadata combinations for Intel and Apple Silicon")
let metadata = try metadataFor([oldUniversalDMG, fixture.filename, checksum])
guard case .updateAvailable(let fallback) = AppUpdatePolicy.parseLatestReleaseResult(
    metadata, currentVersion: fixture.currentVersion, allowedHosts: fixture.allowedHosts, hostArchitecture: "arm64"
), fallback.dmgDownloadURL == fallbackAsset, fallback.releasePageURL == releasePage else {
    print("Could not prepare the matching native release for staged executable checks")
    exit(2)
}

try writeBundle(fixture.artifact, version: advertisedVersion)
let incoming = executableURL(fixture.artifact)
let fm = FileManager.default
let unsignedArm64 = root.appendingPathComponent("arm64")
for (name, configure) in [
    ("missing executable", {}),
    ("symlinked executable", {
        let sibling = incoming.deletingLastPathComponent().appendingPathComponent("OtherExecutable")
        try fm.copyItem(at: root.appendingPathComponent("universal"), to: sibling)
        try fm.createSymbolicLink(atPath: incoming.path, withDestinationPath: sibling.lastPathComponent)
    }),
    ("nonexecutable file", {
        try fm.copyItem(at: root.appendingPathComponent("universal"), to: incoming)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: incoming.path)
    }),
    ("non-Mach-O executable", {
        try Data("not a Mach-O executable".utf8).write(to: incoming)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: incoming.path)
    }),
    ("arm64-only executable on Intel", { try fm.copyItem(at: unsignedArm64, to: incoming) }),
] as [(String, () throws -> Void)] {
    if fm.fileExists(atPath: incoming.path) { try fm.removeItem(at: incoming) }
    try configure()
    try writeBundle(target, version: fixture.currentVersion)
    let outcome = fixture.install(release: fallback)
    let installed = try bundleField(target)
    if case .failure(.installFailed) = outcome, installed == fixture.currentVersion {
        print("Rejected \(name); original bundle preserved")
    } else {
        expect(false, "\(name): expected rejection and original bundle; got \(outcome), installed \(installed)")
    }
}

fixture.hostArchitecture = "arm64"
try writeBundle(target, version: fixture.currentVersion)
let native = fixture.install(release: fallback)
let nativeVersion = try bundleField(target)
if case .success = native, nativeVersion == advertisedVersion {
    print("Matching arm64 fallback installed with a legacy shared checksum")
} else {
    expect(false, "matching arm64 fallback should install; got \(native), installed \(nativeVersion)")
}

fixture.sharedChecksumFilename = oldUniversalDMG
fixture.nativeChecksum = armChecksum
for filename in [armDMG, prefixedArmDMG, legacyArmDMG] {
    fixture.filename = filename
    guard case .updateAvailable(let mixed) = AppUpdatePolicy.parseLatestReleaseResult(
        try metadataFor([oldUniversalDMG, filename, checksum, armChecksum]),
        currentVersion: fixture.currentVersion, allowedHosts: fixture.allowedHosts, hostArchitecture: "arm64"
    ) else {
        print("Could not prepare the mixed Universal/native release")
        exit(2)
    }
    try writeBundle(target, version: fixture.currentVersion)
    let mixedInstall = fixture.install(release: mixed)
    let mixedVersion = try bundleField(target)
    if case .success = mixedInstall, mixedVersion == advertisedVersion {
        print("Mixed release \(filename) installed using the native checksum")
    } else {
        expect(false, "\(filename) should install using the native checksum; got \(mixedInstall), installed \(mixedVersion)")
    }
}
fixture.filename = armDMG
fixture.sharedChecksumFilename = nil
fixture.nativeChecksum = nil

let hostOS = ProcessInfo.processInfo.operatingSystemVersion
let exactMinimum = "\(hostOS.majorVersion).\(hostOS.minorVersion).\(hostOS.patchVersion)"
let futureMinimum = "\(hostOS.majorVersion).\(hostOS.minorVersion).\(hostOS.patchVersion + 1)"
for (name, architecture, binary, minimumOS, minimums, compatible) in [
    ("declared current patch", "x86_64", "universal", exactMinimum, nil, true),
    ("declared newer patch", "x86_64", "universal", futureMinimum, nil, false),
    ("malformed declared minimum", "x86_64", "universal", "14..1", nil, false),
    ("architecture-specific newer patch", "x86_64", "universal", "14.0", ["x86_64": futureMinimum], false),
    ("other architecture's declared minimum", "arm64", "universal", "14.0", ["x86_64": futureMinimum], true),
    ("thin deployment target newer than host", "x86_64", "future-x86_64", "14.0", nil, false),
    ("native deployment target newer than host", "x86_64", "mixed-minimum", "14.0", nil, false),
    ("other slice's newer deployment target", "arm64", "mixed-minimum", "14.0", nil, true),
] as [(String, String, String, String, [String: String]?, Bool)] {
    fixture.hostArchitecture = architecture
    try writeBundle(fixture.artifact, version: advertisedVersion, minimumOS: minimumOS, minimumOSByArchitecture: minimums)
    try fm.removeItem(at: incoming)
    try fm.copyItem(at: root.appendingPathComponent(binary), to: incoming)
    try writeBundle(target, version: fixture.currentVersion)
    let outcome = fixture.install(release: fallback)
    let installed = try bundleField(target)
    switch (compatible, outcome) {
    case (true, .success):
        expect(installed == advertisedVersion, "\(name): compatible update was not installed")
    case (false, .failure(.installFailed(let detail))):
        expect(detail.contains("macOS") && installed == fixture.currentVersion,
               "\(name): expected a macOS compatibility failure preserving the original; got \(detail), installed \(installed)")
    default:
        expect(false, "\(name): expected compatibility \(compatible); got \(outcome), installed \(installed)")
    }
}
if regressionFailures != 0 { exit(1) }
print("Verified minimum macOS declarations and native deployment targets before publication")
SWIFT
} > "$work/main.swift"
core="$repo/Sources/DoorayBoardCore"
swiftc -swift-version 6 -warnings-as-errors -module-cache-path "$work/modules" \
    "$work/main.swift" "$core/AppUpdatePolicy.swift" "$core/LoginItemPolicy.swift" \
    "$repo/Sources/DoorayBoardAdapters/UpdateBundleSwap.swift" -o "$work/probe"
"$work/probe" "$work"
