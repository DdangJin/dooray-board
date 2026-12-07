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
        let plistPath = (launchAgentsDir as NSString).appendingPathComponent("\(AppConstants.bundleID).plist")
        return FileManager.default.fileExists(atPath: plistPath) ? plistPath : nil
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
