import CoreFoundation
import CryptoKit
import DoorayBoardCore
import Foundation

public final class DoorayDeepLinkResolver: @unchecked Sendable, DeepLinkResolverPort {
    private let configPath: String
    private let lock = NSLock()
    private var cachedTenant: (id: UInt64, domain: String)?
    private var cachedConfigStat: StatSnapshot?

    public init(
        configPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayConfigRelativePath)
    ) {
        self.configPath = configPath
    }

    public var apiHost: String? {
        resolveDomain()
    }

    // Local preferences need a stable scope, not the raw host or member ID.
    static func accountDiscriminator(host: String, memberId: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("account:\(host):\(memberId)".utf8))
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
        if cachedConfigStat == stat {
            return cachedTenant?.domain
        }
        guard stat.exists, let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)) else {
            return cachedTenant?.domain
        }

        let selection = Self.tenantSelection(from: data)
        if let selection, let domain = selection.domain {
            cachedTenant = (selection.id, domain)
        } else if selection?.id != cachedTenant?.id {
            // Only a confirmed selection of the same tenant may reuse a missing access domain.
            cachedTenant = nil
        }
        cachedConfigStat = stat
        return cachedTenant?.domain
    }

    public static func sanitizeDomain(_ raw: String?) -> String? {
        DeepLinkValidator.sanitizeDomain(raw)
    }

    public static func parseDomain(fromConfigData data: Data) -> String? {
        tenantSelection(from: data)?.domain
    }

    // A missing domain differs from an invalid config: only the former proves the selected ID.
    private static func tenantSelection(from data: Data) -> (id: UInt64, domain: String?)? {
        guard let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let currentId = tenantID(config["currentTenantId"]),
              let domains = config["tenantDomains"] as? [[String: Any]] else { return nil }

        var selected: [String: Any]?
        for entry in domains {
            guard let id = tenantID(entry["id"]) else { return nil }
            guard id == currentId else { continue }
            guard selected == nil else { return nil }
            selected = entry
        }
        guard let selected else { return nil }
        guard let value = selected["accessDomainName"], !(value is NSNull) else { return (currentId, nil) }
        guard let raw = value as? String else { return nil }
        if raw.isEmpty { return (currentId, nil) }
        guard let domain = sanitizeDomain(raw) else { return nil }
        return (currentId, domain)
    }

    private static func tenantID(_ value: Any?) -> UInt64? {
        // Do not coerce booleans or round a floating-point value into a tenant ID.
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber),
              number.compare(0) == .orderedDescending else { return nil }
        return number.uint64Value
    }

    public static func isStrictAsciiDigits(_ value: String?) -> Bool {
        DeepLinkValidator.isStrictAsciiDigits(value)
    }
}
