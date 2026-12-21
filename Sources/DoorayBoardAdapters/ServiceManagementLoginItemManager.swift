import CoreFoundation
import DoorayBoardCore
import Foundation
import ServiceManagement

/// Manages Launch-at-Login via `SMAppService.mainApp` with DMG/AppTranslocation
/// and legacy LaunchAgent coexistence checks.
public final class ServiceManagementLoginItemManager: LoginItemPort, @unchecked Sendable {
    private let bundlePath: String
    private let homeDirectory: String
    private let launchAgentsDir: String

    public init(
        bundlePath: String = Bundle.main.bundlePath,
        homeDirectory: String = NSHomeDirectory(),
        launchAgentsDir: String? = nil
    ) {
        self.bundlePath = bundlePath
        self.homeDirectory = homeDirectory
        if let launchAgentsDir {
            self.launchAgentsDir = launchAgentsDir
        } else {
            let libDir = (homeDirectory as NSString).appendingPathComponent("Library")
            self.launchAgentsDir = (libDir as NSString).appendingPathComponent("LaunchAgents")
        }
    }

    public static func mapSMStatus(_ raw: SMAppService.Status) -> LoginItemStatus {
        switch raw {
        case .notRegistered:
            return .notRegistered
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .notFound
        }
    }

    public var status: LoginItemStatus {
        Self.mapSMStatus(SMAppService.mainApp.status)
    }

    public var locationState: LoginItemLocationState {
        LoginItemPolicy.validateBundlePath(bundlePath, homeDirectory: homeDirectory)
    }

    public var legacyLaunchAgentPath: String? {
        let plist = URL(fileURLWithPath: launchAgentsDir).appendingPathComponent("\(AppConstants.bundleID).plist")
        let files = FileManager.default
        guard let attributes = try? files.attributesOfItem(atPath: plist.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: plist),
              let job = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              job["Label"] as? String == AppConstants.bundleID else { return nil }

        guard Self.hasStartupTrigger(job) else { return nil }

        // launchd uses Program when present, otherwise the first ProgramArguments entry.
        let arguments = job["ProgramArguments"] as? [String]
        if job["ProgramArguments"] != nil && (arguments?.isEmpty ?? true) { return nil }
        let program: String?
        if let declaredProgram = job["Program"] {
            program = declaredProgram as? String
        } else {
            program = arguments?.first
        }
        guard let program, program.hasPrefix("/") else { return nil }
        let executable = URL(fileURLWithPath: program).resolvingSymlinksInPath()
        guard let executableAttributes = try? files.attributesOfItem(atPath: executable.path),
              executableAttributes[.type] as? FileAttributeType == .typeRegular,
              files.isExecutableFile(atPath: executable.path) else { return nil }

        let matchesInstallation = ["/Applications/DoorayBoard.app", bundlePath].contains { path in
            let binaries = URL(fileURLWithPath: path).appendingPathComponent("Contents/MacOS").resolvingSymlinksInPath()
            return executable.path == binaries.appendingPathComponent("DoorayBoard").path
        }
        return matchesInstallation ? plist.path : nil
    }
 
    private static func hasStartupTrigger(_ job: [String: Any]) -> Bool {
        func plistBoolean(_ value: Any?) -> Bool? {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            return flag.boolValue
        }
 
        if plistBoolean(job["RunAtLoad"]) == true || plistBoolean(job["KeepAlive"]) == true { return true }
        guard let keepAlive = job["KeepAlive"] as? [String: Any] else { return false }
 
        // SuccessfulExit implies RunAtLoad in either polarity. PathState can start a job
        // even before initial demand; only check the rule, not the current filesystem state.
        if plistBoolean(keepAlive["SuccessfulExit"]) != nil { return true }
        guard let paths = keepAlive["PathState"] as? [String: Any] else { return false }
        return paths.contains { !$0.key.isEmpty && plistBoolean($0.value) != nil }
    }
 
    public func register() throws {
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    public func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
