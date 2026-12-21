import CryptoKit
import DoorayBoardCore
import Foundation

public final class DoorayDeepLinkResolver: @unchecked Sendable, DeepLinkResolverPort {
    private let configPath: String
    private let lock = NSLock()
    private var cachedDomain: String?
    private var cachedConfigStat: StatSnapshot?
    private var lastResolvedTenantId: String?

    public init(
        configPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayConfigRelativePath)
    ) {
        self.configPath = configPath
    }

    public var apiHost: String? {
        resolveDomain()
    }

    // Local preferences need a stable scope, not the raw tenant domain.
    package static func tenantDiscriminator(for host: String) -> String {
        scopeDiscriminator(host)
    }

    static func accountDiscriminator(host: String, memberId: String) -> String {
        scopeDiscriminator("account:\(host):\(memberId)")
    }

    private static func scopeDiscriminator(_ value: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(value.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        DeepLinkValidator.buildChannelURL(
            domain: resolveDomain(),
            channelId: channelId,
            memberId: memberId
        )
    }

    public func resolveDomain() -> String? {
        lock.lock()
        defer { lock.unlock() }

        let stat = StatSnapshot.capture(path: configPath)
        if stat.exists, cachedConfigStat == stat {
            return cachedDomain
        }
        guard stat.exists,
              let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
              let config = Self.tenantConfig(data) else { return cachedDomain }

        let switchedTenant: Bool
        if let current = config.currentId, let previous = lastResolvedTenantId {
            switchedTenant = current != previous
        } else {
            switchedTenant = false
        }

        let resolved = Self.domain(in: config, requireCurrentTenant: switchedTenant)
        guard switchedTenant || config.domains.isEmpty || resolved != nil else { return cachedDomain }
        cachedDomain = resolved
        cachedConfigStat = stat
        // Keep detecting the switch while the selected tenant's entry is incomplete.
        if resolved != nil, let current = config.currentId {
            lastResolvedTenantId = current
        }
        return resolved
    }

    public static func sanitizeDomain(_ raw: String?) -> String? {
        DeepLinkValidator.sanitizeDomain(raw)
    }

    public static func parseDomain(fromConfigData data: Data) -> String? {
        tenantConfig(data).flatMap { domain(in: $0, requireCurrentTenant: false) }
    }

    private typealias TenantConfig = (currentId: String?, domains: [[String: Any]])

    private static func tenantConfig(_ data: Data) -> TenantConfig? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let domains = obj["tenantDomains"] as? [[String: Any]] else { return nil }
        let currentId = (obj["currentTenantId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (currentId?.isEmpty == false ? currentId : nil, domains)
    }

    private static func domain(in config: TenantConfig, requireCurrentTenant: Bool) -> String? {
        let (currentId, domains) = config
        let preferredEntry: [String: Any]?
        if let currentId, let matched = domains.first(where: { ($0["id"] as? String) == currentId }) {
            preferredEntry = matched
        } else if requireCurrentTenant {
            return nil
        } else if let def = domains.first(where: { ($0["default"] as? Bool) == true }) {
            preferredEntry = def
        } else {
            preferredEntry = domains.first
        }

        guard let entry = preferredEntry else { return nil }
        return sanitizeDomain(entry["accessDomainName"] as? String)
            ?? sanitizeDomain(entry["domain"] as? String)
    }

    public static func isStrictAsciiDigits(_ value: String?) -> Bool {
        DeepLinkValidator.isStrictAsciiDigits(value)
    }
}
