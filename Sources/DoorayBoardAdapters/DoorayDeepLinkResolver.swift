import CryptoKit
import DoorayBoardCore
import Foundation

public final class DoorayDeepLinkResolver: @unchecked Sendable, DeepLinkResolverPort {
    private let configPath: String
    private let lock = NSLock()
    private var cachedDomain: String?
    private var cachedConfigStat: StatSnapshot?
    private var cachedTenantIdentity: TenantIdentity?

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

        let entry = Self.preferredEntry(in: config)
        let resolved = entry.flatMap(Self.domain(in:))
        let identity: TenantIdentity?
        if let domains = config.domains {
            identity = entry.flatMap { Self.identity(of: $0, tenantCount: domains.count) }
        } else {
            // A partial config can report a tenant switch before its domain list is usable.
            guard let currentId = config.currentId else { return cachedDomain }
            identity = .id(currentId)
        }
        // A transient domain failure can only reuse a host from the same selection.
        if resolved == nil, let identity, identity == cachedTenantIdentity {
            return cachedDomain
        }
        cachedDomain = resolved
        cachedTenantIdentity = resolved == nil ? nil : identity
        cachedConfigStat = stat
        return resolved
    }

    public static func sanitizeDomain(_ raw: String?) -> String? {
        DeepLinkValidator.sanitizeDomain(raw)
    }

    public static func parseDomain(fromConfigData data: Data) -> String? {
        tenantConfig(data).flatMap(preferredEntry(in:)).flatMap(domain(in:))
    }

    private typealias TenantConfig = (currentId: String?, domains: [[String: Any]]?)

    private enum TenantIdentity: Equatable {
        case id(String)
        case soleAnonymousTenant
    }

    private static func identity(of entry: [String: Any], tenantCount: Int) -> TenantIdentity? {
        if let id = entry["id"] as? String, !id.isEmpty {
            return .id(id)
        }
        // Legacy single-tenant configs can omit the ID. With multiple entries there is no stable match.
        return tenantCount == 1 ? .soleAnonymousTenant : nil
    }

    private static func tenantConfig(_ data: Data) -> TenantConfig? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let currentId = (obj["currentTenantId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (currentId?.isEmpty == false ? currentId : nil, obj["tenantDomains"] as? [[String: Any]])
    }

    private static func preferredEntry(in config: TenantConfig) -> [String: Any]? {
        guard let domains = config.domains else { return nil }
        if let currentId = config.currentId {
            return domains.first(where: { ($0["id"] as? String) == currentId })
        }
        return domains.first(where: { ($0["default"] as? Bool) == true }) ?? domains.first
    }

    private static func domain(in entry: [String: Any]) -> String? {
        sanitizeDomain(entry["accessDomainName"] as? String)
            ?? sanitizeDomain(entry["domain"] as? String)
    }

    public static func isStrictAsciiDigits(_ value: String?) -> Bool {
        DeepLinkValidator.isStrictAsciiDigits(value)
    }
}
