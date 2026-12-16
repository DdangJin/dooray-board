import AppKit
import DoorayBoardCore

@MainActor
final class BannerMessageListView: NSScrollView {
    private enum ScrollAnchor {
        case bottom
        case summary(CGFloat)
        case row(index: Int, offset: CGFloat)
    }

    weak var card: BannerCardView?
    private(set) var rowIDs: [UUID] = []
    private(set) var contentHeight: CGFloat = 0
    private var rows: [UUID: BannerMessageRowView] = [:]
    private var needsInitialScroll = true
    private let messageDocument = BannerMessageDocumentView()
    private var summaryLabel: NSTextField?
    private var summaryTag: BannerActionTagView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        borderType = .noBorder
        drawsBackground = false
        hasHorizontalScroller = false
        horizontalScrollElasticity = .none
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        documentView = messageDocument
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(
        messages: [DoorayNotification], width: CGFloat, fontScale: CGFloat, calendar: Calendar,
        mentionBuilder: MentionAttributedTextBuilder, reduceMotion: Bool, summary: CardSummaryResult? = nil,
        highContrast: Bool = false
    ) {
        let anchor = scrollAnchor()
        let nextIDs = messages.map(\.id)
        if nextIDs != rowIDs {
            let nextIDSet = Set(nextIDs)
            for id in rowIDs where !nextIDSet.contains(id) {
                if let row = rows.removeValue(forKey: id) {
                    row.clear()
                    row.removeFromSuperview()
                }
            }
        }

        var y: CGFloat = 0
        if let summary {
            let label = summaryLabel ?? NSTextField(wrappingLabelWithString: "")
            if summaryLabel == nil { messageDocument.addSubview(label) }
            summaryLabel = label
            label.stringValue = "AI 요약\n\(summary.text)"
            let spoken = summary.actionTag.map { "\($0), " } ?? ""
            label.setAccessibilityLabel("AI 요약, \(spoken)\(summary.text)")
            label.textColor = BoardColors.textPrimary
            label.font = .systemFont(ofSize: round(13 * fontScale), weight: .medium)
            label.preferredMaxLayoutWidth = width - 14
            label.frame = NSRect(x: 0, y: 5, width: width - 14, height: ceil(label.intrinsicContentSize.height))
            if let action = summary.actionTag {
                let tag = summaryTag ?? BannerActionTagView()
                if summaryTag == nil { messageDocument.addSubview(tag) }
                summaryTag = tag
                tag.configure(action, scale: fontScale, highContrast: highContrast)
                let size = tag.intrinsicContentSize
                tag.frame = NSRect(x: width - 14 - size.width, y: 5, width: size.width, height: size.height)
            } else {
                summaryTag?.removeFromSuperview()
                summaryTag = nil
            }
            y = label.frame.maxY + 8
        } else {
            removeSummary()
        }
        for message in messages {
            let row: BannerMessageRowView
            if let existing = rows[message.id] {
                row = existing
            } else {
                row = BannerMessageRowView()
                rows[message.id] = row
                messageDocument.addSubview(row)
            }
            let height = row.update(
                message, width: width, fontScale: fontScale, calendar: calendar,
                mentionBuilder: mentionBuilder, reduceMotion: reduceMotion
            )
            row.frame = NSRect(x: 0, y: y, width: width, height: height)
            y += height
        }

        let target: CGFloat?
        switch anchor {
        case .bottom:
            target = nil
        case let .summary(offset):
            target = summaryLabel == nil ? 0 : offset
        case let .row(index, offset):
            if let row = rows[rowIDs[index]] {
                target = row.frame.minY + min(offset, max(0, row.frame.height - 1))
            } else if let successor = rowIDs.dropFirst(index + 1).lazy.compactMap({ self.rows[$0] }).first {
                target = successor.frame.minY
            } else {
                target = nil
            }
        }
        rowIDs = nextIDs
        contentHeight = y
        messageDocument.setFrameSize(NSSize(width: width, height: y))
        restoreOffset(target ?? maximumOffset)
    }

    private func removeSummary() {
        summaryTag?.removeFromSuperview()
        summaryTag = nil
        summaryLabel?.stringValue = ""
        summaryLabel?.setAccessibilityLabel(nil)
        summaryLabel?.removeFromSuperview()
        summaryLabel = nil
    }

    func clear() {
        removeSummary()
        guard !rowIDs.isEmpty else { return }
        for row in rows.values {
            row.clear()
            row.removeFromSuperview()
        }
        rows.removeAll()
        rowIDs.removeAll()
        needsInitialScroll = true
        contentHeight = 0
        messageDocument.setFrameSize(.zero)
        restoreOffset(0)
    }

    override func scrollWheel(with event: NSEvent) {
        if let card {
            card.scrollWheel(with: event)
        } else {
            scrollVertically(with: event)
        }
    }

    func scrollVertically(with event: NSEvent) {
        super.scrollWheel(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldViewport = rowIDs.isEmpty ? nil : contentView.bounds
        super.setFrameSize(newSize)
        if let oldViewport { restoreAfterResize(from: oldViewport) }
    }

    override func tile() {
        let oldViewport = rowIDs.isEmpty ? nil : contentView.bounds
        super.tile()
        if let oldViewport { restoreAfterResize(from: oldViewport) }
    }

    private func restoreAfterResize(from oldViewport: NSRect) {
        guard !rowIDs.isEmpty, oldViewport.size != contentView.bounds.size else { return }
        let followBottom = needsInitialScroll || contentHeight - oldViewport.maxY <= 2
        restoreOffset(followBottom ? maximumOffset : oldViewport.minY)
    }

    private var maximumOffset: CGFloat { max(0, contentHeight - contentView.bounds.height) }

    private func restoreOffset(_ y: CGFloat) {
        guard contentView.bounds.height > 0 else { return }
        if !rowIDs.isEmpty { needsInitialScroll = false }
        let origin = NSPoint(x: 0, y: min(max(0, y), maximumOffset))
        guard contentView.bounds.origin != origin else { return }
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }

    private func scrollAnchor() -> ScrollAnchor {
        let top = contentView.bounds.minY
        if !needsInitialScroll, maximumOffset - top > 2 {
            if let summaryLabel, top < summaryLabel.frame.maxY { return .summary(top) }
            for (index, id) in rowIDs.enumerated() {
                if let row = rows[id], row.frame.maxY > top {
                    return .row(index: index, offset: max(0, top - row.frame.minY))
                }
            }
        }
        return .bottom
    }
}

@MainActor
private final class BannerMessageDocumentView: NSView {
    override var isFlipped: Bool { true }

    override func accessibilityChildren() -> [Any]? {
        subviews.filter { $0.isAccessibilityElement() }.sorted { $0.frame.minY < $1.frame.minY }
    }
}

@MainActor
private final class BannerMessageRowView: NSView {
    private let heading = BannerMessageRowView.makeLabel()
    private let body = BannerMessageRowView.makeLabel()
    private let attachmentTitle = BannerMessageRowView.makeLabel()
    private let attachmentText = BannerMessageRowView.makeLabel()
    private var preview: BannerMediaPreviewView?
    private var spokenText = ""

    init() {
        super.init(frame: .zero)
        addSubview(heading)
        addSubview(body)
        addSubview(attachmentTitle)
        addSubview(attachmentText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { spokenText.isEmpty ? nil : spokenText }

    func clear() {
        clearMedia()
        heading.stringValue = ""
        body.stringValue = ""
        attachmentTitle.stringValue = ""
        attachmentText.stringValue = ""
        spokenText = ""
    }

    private func clearMedia() {
        preview?.animates = false
        preview?.update(data: nil, maxSize: .zero)
    }

    func update(
        _ message: DoorayNotification, width: CGFloat, fontScale: CGFloat, calendar: Calendar,
        mentionBuilder: MentionAttributedTextBuilder, reduceMotion: Bool
    ) -> CGFloat {
        let time = BoardFormatters.formatTime(message.deliveredDate, calendar: calendar)
        let sender = message.sender?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let metadata = sender.isEmpty ? time : "\(sender) · \(time)"
        heading.stringValue = metadata
        heading.font = .systemFont(ofSize: round(11 * fontScale), weight: .semibold)
        heading.textColor = BoardColors.textWhite(alpha: 0.90)

        if let data = message.attachment?.previewData {
            let media: BannerMediaPreviewView
            if let preview {
                media = preview
            } else {
                media = BannerMediaPreviewView()
                media.imageScaling = .scaleProportionallyDown
                media.imageAlignment = .alignTopLeft
                media.setAccessibilityElement(false)
                addSubview(media)
                preview = media
            }
            // Decode at the height limit; horizontal fitting below does not depend on the old width.
            media.update(data: data, maxSize: NSSize(width: CGFloat.greatestFiniteMagnitude, height: 72))
            media.animates = !reduceMotion && media.image != nil
        } else {
            clearMedia()
        }

        let attachment = message.attachment
        var title = attachment?.title ?? ""
        let text = attachment?.text ?? ""
        let original = message.cleanBody.isEmpty ? message.body : message.cleanBody
        if let attachment, attachment.extraCount > 0 {
            let appendix = "+\(attachment.extraCount)개 첨부"
            title = title.isEmpty ? appendix : "\(title) (\(appendix))"
        } else if title.isEmpty, text.isEmpty, original.isEmpty,
                  attachment?.previewData != nil || attachment?.validLinkURL != nil {
            title = "첨부"
        }
        body.attributedStringValue = mentionBuilder.attributedString(
            text: original, baseFont: .systemFont(ofSize: round(13 * fontScale)),
            baseColor: BoardColors.textWhite(alpha: 0.94)
        )
        attachmentTitle.attributedStringValue = mentionBuilder.attributedString(
            text: title, baseFont: .systemFont(ofSize: round(12 * fontScale), weight: .semibold),
            baseColor: BoardColors.attachmentTitle()
        )
        attachmentText.attributedStringValue = mentionBuilder.attributedString(
            text: text, baseFont: .systemFont(ofSize: round(12 * fontScale)),
            baseColor: BoardColors.textWhite(alpha: 0.90)
        )
        spokenText = [metadata, original, title, text].filter { !$0.isEmpty }.joined(separator: ", ")

        // Leave room for the overlay scroller without narrowing the document to its visible width.
        let textWidth = max(1, width - 14)
        var y: CGFloat = 6
        place(heading, width: textWidth, y: &y)
        place(body, width: textWidth, y: &y)
        if let preview, preview.image != nil {
            let size = preview.intrinsicContentSize
            let scale = min(1, textWidth / size.width)
            preview.frame = NSRect(x: 0, y: y, width: size.width * scale, height: size.height * scale)
            y += ceil(preview.frame.height) + 3
        }
        place(attachmentTitle, width: textWidth, y: &y)
        place(attachmentText, width: textWidth, y: &y)
        return y + 3
    }

    private func place(_ label: NSTextField, width: CGFloat, y: inout CGFloat) {
        label.isHidden = label.stringValue.isEmpty
        guard !label.isHidden else { return }
        label.preferredMaxLayoutWidth = width
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 0, y: y, width: width, height: height)
        y += height + 3
    }

    private static func makeLabel() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.isSelectable = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.setAccessibilityElement(false)
        return label
    }
}
