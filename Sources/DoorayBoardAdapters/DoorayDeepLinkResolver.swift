import DoorayBoardCore
import Foundation

public final class DoorayDeepLinkResolver: @unchecked Sendable, DeepLinkResolverPort {
    private let configPath: String
    private let lock = NSLock()
    private var cachedDomain: String?
    private var cachedConfigStat: StatSnapshot?

    public init(
        configPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayConfigRelativePath)
    ) {
        self.configPath = configPath
    }

    public var apiHost: String? {
        resolveDomain()
    }

    public func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        DeepLinkValidator.buildChannelURL(
            domain: resolveDomain(),
            channelId: channelId,
            memberId: memberId
        )
    }

    public func resolveDomain() -> String? {
        let stat = StatSnapshot.capture(path: configPath)
        lock.lock()
        if stat.exists, let cached = cachedDomain, !cached.isEmpty, cachedConfigStat == stat {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard stat.exists,
              let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
              let resolved = Self.parseDomain(fromConfigData: data),
              !resolved.isEmpty else {
            lock.lock()
            let fallback = cachedDomain
            lock.unlock()
            return fallback
        }

        lock.lock()
        cachedDomain = resolved
        cachedConfigStat = stat
        lock.unlock()
        return resolved
    }

    public static func sanitizeDomain(_ raw: String?) -> String? {
        DeepLinkValidator.sanitizeDomain(raw)
    }

    public static func parseDomain(fromConfigData data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let domains = obj["tenantDomains"] as? [[String: Any]], !domains.isEmpty else {
            return nil
        }

        let currentId = (obj["currentTenantId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredEntry: [String: Any]?
        if let currentId, !currentId.isEmpty,
           let matched = domains.first(where: { ($0["id"] as? String) == currentId }) {
            preferredEntry = matched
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
