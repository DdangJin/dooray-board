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
        guard let domain = resolveDomain(), !domain.isEmpty,
              Self.isStrictAsciiDigits(channelId), let chId = channelId,
              Self.isStrictAsciiDigits(memberId), let memId = memberId else {
            return nil
        }
        return URL(string: "dooray-messenger-pubo://\(domain)/messenger/channel/\(chId)?memberId=\(memId)")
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
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        if host.lowercased().hasPrefix("https://") {
            host = String(host.dropFirst("https://".count))
        } else if host.lowercased().hasPrefix("http://") {
            host = String(host.dropFirst("http://".count))
        }
        while host.hasSuffix("/") {
            host.removeLast()
        }
        guard !host.isEmpty, host.contains("."), !host.contains(".."),
              !host.hasPrefix("."), !host.hasSuffix("."),
              !host.hasPrefix("-"), !host.hasSuffix("-") else {
            return nil
        }
        let validHostScalars = host.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57)   // 0-9
                || (v >= 65 && v <= 90)   // A-Z
                || (v >= 97 && v <= 122)  // a-z
                || v == 46                // .
                || v == 45                // -
        }
        return validHostScalars ? host : nil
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
        guard let value, !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }
}
