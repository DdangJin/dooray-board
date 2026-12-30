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
    private var summaryView: BannerSummaryView?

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
            let view = summaryView ?? BannerSummaryView()
            summaryView = view
            if view.superview == nil { messageDocument.addSubview(view) }
            view.configure(summary, width: width - 14, fontScale: fontScale, highContrast: highContrast, maxLines: 0)
            view.frame = NSRect(origin: NSPoint(x: 0, y: 5), size: view.intrinsicContentSize)
            y = view.frame.maxY + 8
        } else {
            removeSummary()
        }
        for (index, message) in messages.enumerated() {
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
                mentionBuilder: mentionBuilder, reduceMotion: reduceMotion,
                showsDivider: index < messages.count - 1, highContrast: highContrast
            )
            row.frame = NSRect(x: 0, y: y, width: width, height: height)
            y += height
        }

        let target: CGFloat?
        switch anchor {
        case .bottom:
            target = nil
        case let .summary(offset):
            if let summaryView, !summaryView.isHidden {
                target = min(offset, max(0, summaryView.frame.maxY - 1))
            } else {
                target = 0
            }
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

    func refreshTimestamps(messages: [DoorayNotification], calendar: Calendar) {
        for message in messages {
            rows[message.id]?.updateTimestamp(message.deliveredDate, calendar: calendar)
        }
    }

    private func removeSummary() {
        guard let summaryView, !summaryView.isHidden else { return }
        summaryView.clear()
        summaryView.removeFromSuperview()
    }

    func clear() {
        removeSummary()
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
        let oldViewport = contentHeight > 0 ? contentView.bounds : nil
        super.setFrameSize(newSize)
        if let oldViewport { restoreAfterResize(from: oldViewport) }
    }

    override func tile() {
        let oldViewport = contentHeight > 0 ? contentView.bounds : nil
        super.tile()
        if let oldViewport { restoreAfterResize(from: oldViewport) }
    }

    private func restoreAfterResize(from oldViewport: NSRect) {
        guard contentHeight > 0, oldViewport.size != contentView.bounds.size else { return }
        let followBottom = needsInitialScroll || contentHeight - oldViewport.maxY <= 2
        restoreOffset(followBottom ? maximumOffset : oldViewport.minY)
    }

    /// Whether a wheel event would still move the messages. A positive delta shows earlier ones.
    func canScroll(by deltaY: CGFloat) -> Bool {
        let offset = contentView.bounds.minY
        return deltaY > 0 ? offset > 0.5 : offset < maximumOffset - 0.5
    }

    private var maximumOffset: CGFloat { max(0, contentHeight - contentView.bounds.height) }

    private func restoreOffset(_ y: CGFloat) {
        guard contentView.bounds.height > 0 else { return }
        if contentHeight > 0 { needsInitialScroll = false }
        let origin = NSPoint(x: 0, y: min(max(0, y), maximumOffset))
        guard contentView.bounds.origin != origin else { return }
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }

    private func scrollAnchor() -> ScrollAnchor {
        let top = contentView.bounds.minY
        if !needsInitialScroll, maximumOffset - top > 2 {
            if let summaryView, !summaryView.isHidden, top < summaryView.frame.maxY { return .summary(top) }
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
final class BannerSummaryView: NSView {
    private let title = NSTextField(labelWithString: "AI 요약")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let actionBadge = BannerActionTagView()
    private var measuredSize = NSSize.zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        layer?.borderColor = BoardColors.textWhite(alpha: 0.60).cgColor
        title.textColor = BoardColors.textWhite(alpha: 0.88)
        body.textColor = BoardColors.textPrimary
        body.lineBreakMode = .byWordWrapping
        title.setAccessibilityElement(false)
        body.setAccessibilityElement(false)
        addSubview(title)
        addSubview(actionBadge)
        addSubview(body)
        isHidden = true
        actionBadge.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { measuredSize }

    func configure(_ summary: CardSummaryResult, width: CGFloat, fontScale: CGFloat, highContrast: Bool, maxLines: Int) {
        let insetX: CGFloat = 8
        let insetY: CGFloat = 6
        let bodyWidth = width - 2 * insetX
        title.font = .systemFont(ofSize: round(11 * fontScale), weight: .semibold)
        body.font = .systemFont(ofSize: round(13 * fontScale), weight: .medium)
        body.maximumNumberOfLines = maxLines
        body.cell?.truncatesLastVisibleLine = maxLines > 0
        body.preferredMaxLayoutWidth = bodyWidth
        // Hard breaks bypass the line limit in the field's intrinsic height.
        if maxLines > 0, summary.text.contains(where: \.isNewline) {
            body.stringValue = summary.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        } else {
            body.stringValue = summary.text
        }
        actionBadge.configure(summary.actionTag, scale: fontScale, highContrast: highContrast)

        let titleSize = title.fittedFrameSize
        let tagSize = actionBadge.isHidden ? .zero : actionBadge.intrinsicContentSize
        let titleHeight = ceil(titleSize.height)
        let headerHeight = max(titleHeight, tagSize.height)
        title.frame = NSRect(x: insetX, y: insetY + floor((headerHeight - titleHeight) / 2),
                             width: ceil(titleSize.width), height: titleHeight)
        if !actionBadge.isHidden {
            actionBadge.frame = NSRect(x: title.frame.maxX + 6, y: insetY + floor((headerHeight - tagSize.height) / 2),
                               width: tagSize.width, height: tagSize.height)
        }
        body.frame = NSRect(x: insetX, y: insetY + headerHeight + 4,
                            width: bodyWidth, height: ceil(body.intrinsicContentSize.height))
        measuredSize = NSSize(width: width, height: body.frame.maxY + insetY)
        layer?.borderWidth = highContrast ? 1 : 0

        let spokenTag = summary.actionTag.map { "\($0), " } ?? ""
        setAccessibilityLabel("AI 요약, \(spokenTag)\(summary.text)")
        setAccessibilityElement(true)
        isHidden = false
        invalidateIntrinsicContentSize()
    }

    func clear() {
        isHidden = true
        body.stringValue = ""
        actionBadge.configure(nil, scale: 1, highContrast: false)
        setAccessibilityLabel(nil)
        setAccessibilityElement(false)
        measuredSize = .zero
        setFrameSize(.zero)
        invalidateIntrinsicContentSize()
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
    private final class Divider: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let timestamp = NSTextField(labelWithString: "")
    private let senderLabel = BannerMessageRowView.makeLabel()
    private let body = BannerMessageRowView.makeLabel()
    private let attachmentTitle = BannerMessageRowView.makeLabel()
    private let attachmentText = BannerMessageRowView.makeLabel()
    private var divider: Divider?
    private var preview: BannerMediaPreviewView?

    init() {
        super.init(frame: .zero)
        timestamp.setAccessibilityElement(false)
        addSubview(timestamp)
        addSubview(senderLabel)
        addSubview(body)
        addSubview(attachmentTitle)
        addSubview(attachmentText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? {
        let text = [senderLabel, timestamp, body, attachmentTitle, attachmentText]
            .map(\.stringValue).filter { !$0.isEmpty }.joined(separator: ", ")
        return text.isEmpty ? nil : text
    }

    func clear() {
        clearMedia()
        timestamp.stringValue = ""
        senderLabel.stringValue = ""
        body.stringValue = ""
        attachmentTitle.stringValue = ""
        attachmentText.stringValue = ""
    }

    private func clearMedia() {
        preview?.animates = false
        preview?.update(data: nil, maxSize: .zero)
    }

    func updateTimestamp(_ date: Date, calendar: Calendar) {
        timestamp.stringValue = BoardFormatters.formatTime(date, calendar: calendar)
    }

    func update(
        _ message: DoorayNotification, width: CGFloat, fontScale: CGFloat, calendar: Calendar,
        mentionBuilder: MentionAttributedTextBuilder, reduceMotion: Bool, showsDivider: Bool, highContrast: Bool
    ) -> CGFloat {
        updateTimestamp(message.deliveredDate, calendar: calendar)
        timestamp.font = .monospacedDigitSystemFont(ofSize: round(11 * fontScale), weight: .regular)
        timestamp.textColor = BoardColors.textWhite(alpha: highContrast ? 0.94 : 0.75)

        // Every formatted HH:mm has the same measured width as 00:00 with fixed-width digits.
        let timeSize = timestamp.fittedFrameSize
        let padding: CGFloat = 6
        timestamp.frame = NSRect(x: 0, y: padding, width: ceil(timeSize.width), height: ceil(timeSize.height))
        let textX = timestamp.frame.maxX + 8
        let usableWidth = width - 14 // Leave room for the overlay scroller.
        let textWidth = max(1, usableWidth - textX)

        let sender = message.sender?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        senderLabel.stringValue = sender
        senderLabel.font = .systemFont(ofSize: round(12 * fontScale), weight: .semibold)
        senderLabel.textColor = BoardColors.senderColor(priority: message.priority)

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
            media.update(data: data, maxSize: NSSize(width: textWidth, height: 72))
            media.animates = !reduceMotion && media.image != nil
        } else {
            clearMedia()
        }

        let attachment = message.attachment
        var title = attachment?.title ?? ""
        let text = attachment?.text ?? ""
        let original = message.cleanBody
        if let attachment, attachment.extraCount > 0 {
            let appendix = "+\(attachment.extraCount)개 첨부"
            title = title.isEmpty ? appendix : "\(title) (\(appendix))"
        } else if title.isEmpty, text.isEmpty, original.isEmpty,
                  attachment?.previewData != nil || attachment?.validLinkURL != nil {
            title = "첨부"
        }
        body.attributedStringValue = mentionBuilder.messageBody(
            message, body: original, layout: .full, baseFont: .systemFont(ofSize: round(13 * fontScale)),
            baseColor: BoardColors.textPrimary, highContrast: highContrast
        )
        attachmentTitle.attributedStringValue = mentionBuilder.attributedString(
            text: title, baseFont: .systemFont(ofSize: round(12 * fontScale), weight: .semibold),
            baseColor: BoardColors.attachmentTitle()
        )
        attachmentText.attributedStringValue = mentionBuilder.attributedString(
            text: text, baseFont: .systemFont(ofSize: round(12 * fontScale)),
            baseColor: BoardColors.textWhite(alpha: 0.90)
        )

        let spacing: CGFloat = 3
        var y = padding
        place(senderLabel, x: textX, width: textWidth, spacing: spacing, y: &y)
        place(body, x: textX, width: textWidth, spacing: spacing, y: &y)
        if let preview, preview.image != nil {
            preview.frame = NSRect(origin: NSPoint(x: textX, y: y), size: preview.intrinsicContentSize)
            y = preview.frame.maxY + spacing
        }
        place(attachmentTitle, x: textX, width: textWidth, spacing: spacing, y: &y)
        place(attachmentText, x: textX, width: textWidth, spacing: spacing, y: &y)
        let height = ceil(max(timestamp.frame.maxY, y - spacing)) + padding
        if showsDivider {
            let line: Divider
            if let divider {
                line = divider
            } else {
                line = Divider()
                line.setAccessibilityElement(false)
                line.wantsLayer = true
                line.layer?.backgroundColor = BoardColors.textPrimary.cgColor
                addSubview(line)
                divider = line
            }
            line.isHidden = false
            line.alphaValue = highContrast ? 0.36 : 0.14
            line.frame = NSRect(x: 0, y: height, width: usableWidth, height: 1)
            return height + 1
        }
        divider?.isHidden = true
        return height
    }

    private func place(_ label: NSTextField, x: CGFloat, width: CGFloat, spacing: CGFloat, y: inout CGFloat) {
        label.isHidden = label.stringValue.isEmpty
        guard !label.isHidden else { return }
        label.preferredMaxLayoutWidth = width
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: x, y: y, width: width, height: height)
        y += height + spacing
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
