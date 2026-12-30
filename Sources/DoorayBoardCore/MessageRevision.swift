import Foundation

/// What the sender did to a message after it was delivered.
/// The delivered text stays in `cleanBody`: matching, filters and repeat folding depend on it.
public struct MessageRevision: Equatable, Hashable, Sendable {
    /// The latest text, or `nil` if the message was only deleted.
    public var editedText: String?
    public var isDeleted: Bool

    public init(editedText: String? = nil, isDeleted: Bool = false) {
        self.editedText = editedText
        self.isDeleted = isDeleted
    }

    /// The words carry the meaning, so no surface depends on color or strikethrough alone.
    public var label: String { isDeleted ? "삭제되었음" : "수정되었음" }
}

/// An edit or a deletion of one message, reported by the server.
public struct MessageChange: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case edited(String)
        case deleted
    }

    /// The thread's own ID for a reply.
    public let channelId: String
    public let seq: Int64
    public let kind: Kind

    public init(channelId: String, seq: Int64, kind: Kind) {
        self.channelId = channelId
        self.seq = seq
        self.kind = kind
    }
}

extension DoorayNotification {
    /// The text before the edit, when it differs from the latest text.
    package var supersededBody: String? {
        guard let edited = revision?.editedText, !cleanBody.isEmpty, edited != cleanBody else { return nil }
        return cleanBody
    }

    /// What the message says now. Only summaries use this in place of the delivered text.
    package var currentBody: String { revision?.editedText ?? cleanBody }

    /// The body in one run of plain text, with any later change spelled out.
    package var annotatedBody: String {
        let text = revisedBody
        return forwardedLabel.map { text.isEmpty ? $0 : "\($0)\n\(text)" } ?? text
    }

    /// `annotatedBody` for a surface with one line. The origin comes last, because the end may be cut off.
    package var oneLineBody: String { oneLine(revisedBody) }

    package func oneLine(_ text: String) -> String {
        guard let forwardedFrom, !text.isEmpty else { return (forwardedLabel ?? text).replacingOccurrences(of: "\n", with: " ") }
        return "FW: \(text) (\(forwardedFrom))".replacingOccurrences(of: "\n", with: " ")
    }

    private var revisedBody: String {
        guard let revision else { return cleanBody }
        let latest = currentBody.isEmpty ? revision.label : "\(revision.label) · \(currentBody)"
        return supersededBody.map { "\(latest) (수정 전: \($0))" } ?? latest
    }

    /// The heading Messenger puts above a forwarded message.
    package var forwardedLabel: String? { forwardedFrom.map { "FW: \($0)" } }

    /// Whether the body says something even when the delivered text is empty.
    package var hasBodyAnnotation: Bool { revision != nil || forwardedFrom != nil }
}
