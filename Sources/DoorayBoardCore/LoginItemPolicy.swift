import Foundation

// MARK: - Launch at Login Policy (SMAppService.mainApp + DMG Safeguards)

public enum LoginItemStatus: String, Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

public enum LoginItemLocationState: Equatable, Sendable {
    case eligible
    case translocated
    case mountedVolume
    case outsideApplications
    case notAppBundle

    public var isEligible: Bool {
        self == .eligible
    }
}

public struct LoginItemMenuState: Equatable, Sendable {
    public let title: String
    public let isChecked: Bool
    public let isMixed: Bool
    public let isEnabled: Bool
    public let toolTip: String

    public init(
        title: String,
        isChecked: Bool,
        isMixed: Bool,
        isEnabled: Bool,
        toolTip: String
    ) {
        self.title = title
        self.isChecked = isChecked
        self.isMixed = isMixed
        self.isEnabled = isEnabled
        self.toolTip = toolTip
    }
}

public enum LoginItemToggleResult: Equatable, Sendable {
    case updated(LoginItemStatus)
    case requiresApproval
    case blockedByLocation(LoginItemLocationState)
    case legacyLaunchAgentConfigured(plistPath: String)
    case failed(String)
}

public enum LoginItemPolicy {
    public static func validateBundlePath(_ bundlePath: String, homeDirectory: String) -> LoginItemLocationState {
        let normalized = (bundlePath as NSString).standardizingPath
        guard normalized.hasSuffix(".app") else {
            return .notAppBundle
        }
        if normalized.contains("/AppTranslocation/") {
            return .translocated
        }
        if normalized.hasPrefix("/Volumes/") {
            return .mountedVolume
        }
        let userApps = ((homeDirectory as NSString).appendingPathComponent("Applications") as NSString).standardizingPath + "/"
        if normalized.hasPrefix("/Applications/") || normalized.hasPrefix(userApps) {
            return .eligible
        }
        return .outsideApplications
    }

    public static func menuState(
        status: LoginItemStatus,
        location: LoginItemLocationState,
        hasLegacyStartupConfiguration: Bool
    ) -> LoginItemMenuState {
        switch status {
        case .enabled:
            return LoginItemMenuState(
                title: "로그인 시 자동 시작",
                isChecked: true,
                isMixed: false,
                isEnabled: true,
                toolTip: "macOS 로그인 시 DoorayBoard를 자동으로 실행합니다."
            )
        case .requiresApproval:
            return LoginItemMenuState(
                title: "로그인 시 자동 시작 (시스템 설정 승인 필요…)",
                isChecked: false,
                isMixed: true,
                isEnabled: true,
                toolTip: "시스템 설정 > 일반 > 로그인 항목에서 DoorayBoard를 허용해 주세요."
            )
        case .notRegistered, .notFound:
            if !location.isEligible {
                return LoginItemMenuState(
                    title: "로그인 시 자동 시작 (/Applications 이동 필요)",
                    isChecked: false,
                    isMixed: false,
                    isEnabled: true,
                    toolTip: "DMG·임시 경로에서는 자동 시작을 등록할 수 없습니다. 응용 프로그램(/Applications) 폴더로 이동 후 설정하세요."
                )
            }
            if hasLegacyStartupConfiguration {
                return LoginItemMenuState(
                    title: "로그인 시 자동 시작 (LaunchAgent 설정 있음)",
                    isChecked: true,
                    isMixed: false,
                    isEnabled: true,
                    toolTip: "기존 LaunchAgent 파일에서 자동 시작 설정을 찾았습니다. 등록·실행 상태는 확인하지 않았습니다. 클릭해 전환 방법을 확인하세요."
                )
            }
            return LoginItemMenuState(
                title: "로그인 시 자동 시작",
                isChecked: false,
                isMixed: false,
                isEnabled: true,
                toolTip: "macOS 로그인 시 DoorayBoard를 자동으로 실행합니다."
            )
        }
    }
}
