public enum LogLevel: String, Sendable {
    case debug, info, warning, error
}

/// No free-form message field: titles, server responses and error descriptions are not diagnostic codes.
public struct LogValue: Sendable, ExpressibleByStringLiteral {
    fileprivate let text: String?
    fileprivate let localOnly: Bool

    private init(_ text: String?, localOnly: Bool = false) {
        self.text = text
        self.localOnly = localOnly
    }

    public init(stringLiteral value: StaticString) {
        self = .code(value.description)
    }

    public static func number<T: BinaryInteger>(_ value: T?) -> Self {
        Self(value.map { String($0) })
    }

    public static func bool(_ value: Bool) -> Self { Self(String(value)) }

    public static func id(_ value: String?) -> Self {
        guard let value, value.utf8.count <= 20, DeepLinkValidator.isStrictAsciiDigits(value) else { return Self(nil) }
        return Self(value, localOnly: true)
    }

    /// Only use for controlled enum labels or version numbers, never for user input.
    public static func code(_ value: String) -> Self {
        guard validToken(value) else { return Self(nil) }
        if value.contains("."), !value.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) { return Self(nil) }
        return Self(value)
    }

    fileprivate static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64 && value.utf8.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 46, 95: true
            default: false
            }
        }
    }
}

public struct LogEvent: Sendable {
    public let category: String
    public let level: LogLevel
    package let name: String
    private let fields: [String: LogValue]

    public init(_ category: StaticString, _ event: StaticString, level: LogLevel = .info, fields: [String: LogValue] = [:]) {
        self.category = LogValue.validToken(category.description) ? category.description : "general"
        self.level = level
        self.name = LogValue.validToken(event.description) ? event.description : "invalid"
        self.fields = fields
    }

    private static let reserved: Set<String> = [
        "level", "event", "category", "timestamp", "title", "body", "text", "message", "name", "sender",
        "url", "host", "domain", "path", "cookie", "session", "token", "accesstoken", "authorization", "password",
        "memberid", "userid", "senderid", "viewerid", "email",
    ]

    public var message: String { render(includeIDs: true) }
    public var publicMessage: String { render(includeIDs: false) }

    private func render(includeIDs: Bool) -> String {
        var line = "[\(category)] level=\(level.rawValue) event=\(name)"
        for key in fields.keys.sorted() {
            guard let field = fields[key], let value = field.text, LogValue.validToken(key),
                  !Self.reserved.contains(key.lowercased()), includeIDs || !field.localOnly,
                  field.localOnly == (key == "threadId" || key == "channelId") else { continue }
            line += " \(key)=\(value)"
        }
        return line
    }
}

public extension LoggerPort {
    func log(_ category: StaticString, _ event: StaticString, level: LogLevel = .info, fields: [String: LogValue] = [:]) {
        log(LogEvent(category, event, level: level, fields: fields))
    }
}

package enum MessageAnomaly: String {
    case malformedEnvelope, unsupportedEnvelope, unsupportedLogType
    case identityMismatch, timeMismatch, bodyMismatch, senderMismatch, ambiguous
}

// Each serial receiver owns its counter. Only fixed reason codes are keys, never payloads or IDs.
package struct AnomalyCounter {
    private var counts: [MessageAnomaly: UInt64] = [:]

    package init() {}

    package mutating func record(
        _ reason: MessageAnomaly, source: StaticString, logType: Int? = nil, logger: (any LoggerPort)?
    ) {
        guard let logger else { return }
        let count = (counts[reason] ?? 0) &+ 1
        counts[reason] = count
        guard count.nonzeroBitCount == 1 else { return }
        logger.log("message", "messageAnomaly", level: .warning, fields: [
            "source": .code(source.description), "reason": .code(reason.rawValue),
            "count": .number(count), "logType": .number(logType.flatMap(UInt16.init(exactly:))),
        ])
    }
}

public extension DoorayNotification {
    var logFields: [String: LogValue] {
        var context: [String: LogValue] = ["source": isTest ? "test" : (recId > 0 ? "os" : "server")]
        if let thread { context["threadId"] = .id(thread.channelId) }
        else if let channelId { context["channelId"] = .id(channelId) }
        if let channelSeq { context["seq"] = .number(channelSeq) }
        return context
    }
}

extension DoorayNotification {
    /// The room reason counts first admissions, not presentations of existing receipts.
    func acceptedLogFields(isDelivery: Bool, hasTitleCandidate: @autoclosure () -> Bool) -> [String: LogValue] {
        var fields = logFields
        if isDelivery, recId > 0, !isTest, thread == nil, channelId == nil {
            fields["room"] = hasAmbiguousConversationTitle ? "sharedTitle"
                : hasTitleCandidate() ? "unverifiedTitle" : "unknownTitle"
        }
        return fields
    }
}
