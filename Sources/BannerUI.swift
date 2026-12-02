import AppKit
import Foundation

// MARK: - Shared Interactive Controls & Toast Card UI

final class PillActionButton: NSView {
    private let stack = NSStackView()
    private let leadingImageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingImageView = NSImageView()

    private let baseAlpha: CGFloat
    private let hoverAlpha: CGFloat
    private let borderAlpha: CGFloat
    private let buttonFontSize: CGFloat
    private let buttonIconSize: CGFloat
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateColors() }
    }
    private var isPressed = false {
        didSet { updateColors() }
    }

    var onTap: (() -> Void)?

    init(
        title: String? = nil,
        leadingSymbol: String? = nil,
        trailingSymbol: String? = nil,
        fontSize: CGFloat = 11.5,
        iconSize: CGFloat = 12,
        height: CGFloat = 26,
        horizontalPadding: CGFloat = 10,
        cornerRadius: CGFloat = 8,
        baseAlpha: CGFloat = 0.16,
        hoverAlpha: CGFloat = 0.28,
        borderAlpha: CGFloat = 0.28,
        toolTip: String? = nil,
        onTap: (() -> Void)? = nil
    ) {
        self.baseAlpha = baseAlpha
        self.hoverAlpha = hoverAlpha
        self.borderAlpha = borderAlpha
        self.buttonFontSize = fontSize
        self.buttonIconSize = iconSize
        self.onTap = onTap
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 1.0
        layer?.masksToBounds = true
        self.toolTip = toolTip

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        addSubview(stack)

        if let leadingSymbol, let img = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: title) {
            let cfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .semibold)
            leadingImageView.image = img.withSymbolConfiguration(cfg) ?? img
            leadingImageView.contentTintColor = NSColor.white.withAlphaComponent(0.95)
            leadingImageView.translatesAutoresizingMaskIntoConstraints = false
            leadingImageView.setContentHuggingPriority(.required, for: .horizontal)
            leadingImageView.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(leadingImageView)
        }

        titleLabel.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        if let title, !title.isEmpty {
            titleLabel.stringValue = title
            titleLabel.isHidden = false
        } else {
            titleLabel.isHidden = true
        }
        stack.addArrangedSubview(titleLabel)
        stack.detachesHiddenViews = true

        if let trailingSymbol, let img = NSImage(systemSymbolName: trailingSymbol, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: max(9, iconSize - 2), weight: .bold)
            trailingImageView.image = img.withSymbolConfiguration(cfg) ?? img
            trailingImageView.contentTintColor = NSColor.white.withAlphaComponent(0.85)
            trailingImageView.translatesAutoresizingMaskIntoConstraints = false
            trailingImageView.setContentHuggingPriority(.required, for: .horizontal)
            trailingImageView.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(trailingImageView)
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ text: String?, toolTip: String? = nil) {
        if let text, !text.isEmpty {
            titleLabel.stringValue = text
            titleLabel.isHidden = false
        } else {
            titleLabel.stringValue = ""
            titleLabel.isHidden = true
        }
        if let toolTip {
            self.toolTip = toolTip
        }
    }

    func setLeadingSymbol(_ symbolName: String) {
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: buttonIconSize, weight: .semibold)
            leadingImageView.image = img.withSymbolConfiguration(cfg) ?? img
        }
    }

    func syncHoverFromCursor() {
        guard let win = window else {
            if isHovered { isHovered = false }
            return
        }
        let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let localPt = convert(winPt, from: nil)
        let inside = visibleRect.contains(localPt)
        if isHovered != inside {
            isHovered = inside
        }
    }

    private func updateColors() {
        let bgAlpha: CGFloat
        if isPressed {
            bgAlpha = min(1.0, max(hoverAlpha, baseAlpha) + 0.12)
        } else {
            bgAlpha = isHovered ? hoverAlpha : baseAlpha
        }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(
            (isHovered || isPressed) ? min(1.0, borderAlpha + 0.16) : borderAlpha
        ).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
        isPressed = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? {
        let text = titleLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let digitsOnly = !text.isEmpty && text.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        if text.isEmpty || digitsOnly {
            return toolTip ?? (text.isEmpty ? nil : text)
        }
        return text
    }
    override func accessibilityHelp() -> String? { toolTip }
    override func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap?()
        }
    }
}

final class ClickableAttachmentBox: NSView {
    private let isPrimary: Bool
    private var trackingArea: NSTrackingArea?
    var accessibilitySummary: String?
    private var isHovered = false {
        didSet { updateAppearance() }
    }

    var onTap: (() -> Void)? {
        didSet {
            if onTap == nil {
                isHovered = false
            }
            window?.invalidateCursorRects(for: self)
            updateAppearance()
        }
    }

    init(isPrimary: Bool) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        let canOpen = (onTap != nil)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(
            (canOpen && isHovered) ? 0.14 : (isPrimary ? 0.08 : 0.05)
        ).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = (canOpen && isHovered)
            ? NSColor.systemBlue.withAlphaComponent(0.65).cgColor
            : NSColor.white.withAlphaComponent(0.10).cgColor
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { onTap != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { onTap != nil ? .link : nil }
    override func accessibilityLabel() -> String? { accessibilitySummary ?? toolTip }
    override func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onTap != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if onTap != nil, let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func syncHoverFromCursor() {
        var inside = false
        if onTap != nil, let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
        }
        if isHovered != inside {
            isHovered = inside
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if onTap != nil { isHovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        if onTap == nil {
            super.mouseDown(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let onTap {
            let pt = convert(event.locationInWindow, from: nil)
            if bounds.contains(pt) {
                onTap()
            }
            return
        }
        super.mouseUp(with: event)
    }
}

final class ToastCardView: NSView {
    var onActivate: ((Bool) -> Void)?
    var onDismiss: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var accessibilitySummary: String?

    private var trackingArea: NSTrackingArea?
    private var isCursorInside = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isCursorInside != inside {
            isCursorInside = inside
            onHoverChanged?(inside)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isCursorInside = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isCursorInside = false
        onHoverChanged?(false)
    }

    override func viewDidHide() {
        super.viewDidHide()
        if isCursorInside {
            isCursorInside = false
            onHoverChanged?(false)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { accessibilitySummary ?? toolTip ?? "두레이 알림 배너" }
    override func accessibilityPerformPress() -> Bool {
        guard let onActivate else { return false }
        onActivate(false)
        return true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onActivate?(event.modifierFlags.contains(.option))
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismiss?()
        }
    }
}

final class ToastPanel: NSPanel {
    var notification: DoorayNotification
    var cardSize: NSSize
    private var dismissTimer: Timer?
    private weak var copyButton: PillActionButton?
    private var copyFeedbackWorkItem: DispatchWorkItem?
    private var isHovered = false
    private var isClosing = false

    deinit {
        dismissTimer?.invalidate()
        copyFeedbackWorkItem?.cancel()
    }

    var onDismissRequested: ((ToastPanel) -> Void)?
    var onActivateRequested: ((ToastPanel, Bool) -> Void)?
    var onOpenAttachmentLinkRequested: ((ToastPanel, URL) -> Void)?

    private static let cardWidth: CGFloat = 360
    private static let minCardHeight: CGFloat = 78
    private static let maxCardHeight: CGFloat = 224

    private static let doorayIcon: NSImage = {
        let icon: NSImage
        if FileManager.default.fileExists(atPath: Constants.doorayAppPath) {
            icon = NSWorkspace.shared.icon(forFile: Constants.doorayAppPath)
        } else {
            icon = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Dooray") ?? NSImage()
        }
        icon.size = NSSize(width: 38, height: 38)
        return icon
    }()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(notification: DoorayNotification) {
        self.notification = notification
        let calculatedHeight = ToastPanel.measureHeight(for: notification)
        self.cardSize = NSSize(width: ToastPanel.cardWidth, height: calculatedHeight)

        super.init(
            contentRect: NSRect(origin: .zero, size: self.cardSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.isFloatingPanel = true
        self.appearance = NSAppearance(named: .darkAqua)
        self.sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false

        buildUI()
    }

    func updateSharingType() {
        sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
    }

    private static func displayBodyText(for notification: DoorayNotification) -> String {
        if let sender = notification.sender, !sender.isEmpty {
            return notification.cleanBody.isEmpty ? sender : "\(sender): \(notification.cleanBody)"
        }
        return notification.cleanBody
    }

    private static func formattedAttachmentTitle(for att: NotificationAttachment, linkURL: URL?) -> String? {
        let extraSuffix = att.extraCount > 0 ? " (+\(att.extraCount)개 첨부)" : ""
        if let attTitle = att.title, !attTitle.isEmpty {
            return (linkURL != nil ? "\(attTitle) ↗" : attTitle) + extraSuffix
        }
        if linkURL != nil {
            return "링크 열기 ↗" + extraSuffix
        }
        if att.extraCount > 0 {
            return "첨부 +\(att.extraCount)개"
        }
        return nil
    }

    private static func measureHeight(for notification: DoorayNotification) -> CGFloat {
        let textWidth = cardWidth - 14 - 38 - 12 - 14
        var contentHeight: CGFloat = 14 + 20 // top padding + title row

        if let subtitle = notification.subtitle, !subtitle.isEmpty {
            contentHeight += 2 + 16
        }

        let bodyText = displayBodyText(for: notification)
        if !bodyText.isEmpty {
            let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
            let rect = (bodyText as NSString).boundingRect(
                with: NSSize(width: textWidth, height: 60),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: bodyFont]
            )
            let lineHeight: CGFloat = 17
            let clampedBodyHeight = min(ceil(rect.height), lineHeight * 3)
            contentHeight += 4 + max(lineHeight, clampedBodyHeight)
        }

        if let att = notification.attachment, att.hasContent {
            var attHeight: CGFloat = 12
            let linkURL = att.validLinkURL
            if let displayAttTitle = formattedAttachmentTitle(for: att, linkURL: linkURL) {
                let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
                let rect = (displayAttTitle as NSString).boundingRect(
                    with: NSSize(width: textWidth - 18, height: 22),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: titleFont]
                )
                attHeight += min(ceil(rect.height), 18)
            }
            if let attText = att.text, !attText.isEmpty {
                let textFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
                let rect = (attText as NSString).boundingRect(
                    with: NSSize(width: textWidth - 18, height: 40),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: textFont]
                )
                attHeight += 4 + min(ceil(rect.height), 32)
            }
            contentHeight += 6 + attHeight
        }

        contentHeight += 14 // bottom padding
        return min(max(contentHeight, minCardHeight), maxCardHeight)
    }

    func update(with notification: DoorayNotification) {
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
        self.notification = notification
        let newHeight = ToastPanel.measureHeight(for: notification)
        let oldFrame = self.frame
        self.cardSize = NSSize(width: ToastPanel.cardWidth, height: newHeight)
        buildUI()
        let deltaH = newHeight - oldFrame.height
        let newY = (Preferences.shared.toastPosition == .bottomRight)
            ? oldFrame.origin.y
            : oldFrame.origin.y - deltaH
        let updatedFrame = NSRect(
            x: oldFrame.origin.x,
            y: newY,
            width: ToastPanel.cardWidth,
            height: newHeight
        )
        setFrame(updatedFrame, display: true)

        let insideUpdated = updatedFrame.contains(NSEvent.mouseLocation)
        if isHovered != insideUpdated {
            handleHoverChanged(insideUpdated)
        }
    }

    private func buildUI() {
        let rootRect = NSRect(origin: .zero, size: cardSize)

        let cardView = ToastCardView(frame: rootRect)
        cardView.wantsLayer = true
        let summaryBody = ToastPanel.displayBodyText(for: notification)
        let attSummaryPart = notification.attachment?.title.map { " · \($0)" } ?? ""
        cardView.accessibilitySummary = summaryBody.isEmpty
            ? "\(notification.title)\(attSummaryPart)"
            : "\(notification.title), \(summaryBody)\(attSummaryPart)"
        cardView.onActivate = { [weak self] optionPressed in
            guard let self else { return }
            self.onActivateRequested?(self, optionPressed)
        }
        cardView.onDismiss = { [weak self] in
            guard let self else { return }
            self.onDismissRequested?(self)
        }
        cardView.onHoverChanged = { [weak self] hovered in
            self?.handleHoverChanged(hovered)
        }

        let effectView = NSVisualEffectView(frame: rootRect)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true
        switch notification.priority {
        case .mention:
            effectView.layer?.borderWidth = 1.6
            effectView.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
        case .dm:
            effectView.layer?.borderWidth = 1.4
            effectView.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.82).cgColor
        case .group, .bot:
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            effectView.layer?.borderWidth = 1.0
            effectView.layer?.borderColor = NSColor.white.withAlphaComponent(contrast ? 0.34 : 0.18).cgColor
        }
        cardView.addSubview(effectView)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = ToastPanel.doorayIcon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 9
        iconView.layer?.masksToBounds = true
        effectView.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: notification.title)
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let timeText = notification.isTest
            ? "테스트"
            : toastTimeFormatter.string(from: notification.deliveredDate)
        let timeLabel = NSTextField(labelWithString: timeText)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        timeLabel.toolTip = toastFullDateTimeFormatter.string(from: notification.deliveredDate)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let bannerCopyButton = PillActionButton(
            leadingSymbol: "doc.on.doc",
            iconSize: 9.5,
            height: 20,
            horizontalPadding: 5,
            cornerRadius: 10,
            baseAlpha: 0.12,
            hoverAlpha: 0.24,
            borderAlpha: 0.18,
            toolTip: notification.attachment?.validLinkURL != nil ? "첨부 링크 복사" : "메시지 복사",
            onTap: { [weak self] in
                guard let self else { return }
                let item = self.notification
                let payload: String
                if let url = item.attachment?.validLinkURL {
                    payload = url.absoluteString
                } else {
                    var parts: [String] = []
                    if let sender = item.sender, !sender.isEmpty {
                        parts.append(item.cleanBody.isEmpty ? "[\(item.title)] \(sender)" : "[\(item.title)] \(sender): \(item.cleanBody)")
                    } else if !item.cleanBody.isEmpty {
                        parts.append("[\(item.title)] \(item.cleanBody)")
                    } else {
                        parts.append("[\(item.title)]")
                    }
                    if let attTitle = item.attachment?.title, !attTitle.isEmpty {
                        parts.append(attTitle)
                    }
                    if let attText = item.attachment?.text, !attText.isEmpty {
                        parts.append(attText)
                    }
                    payload = parts.joined(separator: "\n")
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(payload, forType: .string)
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                self.copyFeedbackWorkItem?.cancel()
                self.copyButton?.setLeadingSymbol("checkmark")
                let restore = DispatchWorkItem { [weak self] in
                    self?.copyButton?.setLeadingSymbol("doc.on.doc")
                }
                self.copyFeedbackWorkItem = restore
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: restore)
            }
        )
        self.copyButton = bannerCopyButton

        let closeButton = PillActionButton(
            leadingSymbol: "xmark",
            iconSize: 9.5,
            height: 20,
            horizontalPadding: 5,
            cornerRadius: 10,
            baseAlpha: 0.12,
            hoverAlpha: 0.24,
            borderAlpha: 0.18,
            toolTip: "배너 닫기",
            onTap: { [weak self] in
                guard let self else { return }
                self.onDismissRequested?(self)
            }
        )

        var headerViews: [NSView] = []
        if notification.priority.isHighPriority, let badgeText = notification.priority.badgeText {
            let badgeBox = NSView()
            badgeBox.translatesAutoresizingMaskIntoConstraints = false
            badgeBox.wantsLayer = true
            badgeBox.layer?.cornerRadius = 5
            badgeBox.layer?.backgroundColor = (notification.priority == .mention ? NSColor.systemOrange : NSColor.systemBlue).cgColor
            let badgeLbl = NSTextField(labelWithString: badgeText)
            badgeLbl.translatesAutoresizingMaskIntoConstraints = false
            badgeLbl.font = NSFont.systemFont(ofSize: 9.5, weight: .bold)
            badgeLbl.textColor = .white
            badgeBox.addSubview(badgeLbl)
            NSLayoutConstraint.activate([
                badgeLbl.leadingAnchor.constraint(equalTo: badgeBox.leadingAnchor, constant: 5),
                badgeLbl.trailingAnchor.constraint(equalTo: badgeBox.trailingAnchor, constant: -5),
                badgeLbl.topAnchor.constraint(equalTo: badgeBox.topAnchor, constant: 1.5),
                badgeLbl.bottomAnchor.constraint(equalTo: badgeBox.bottomAnchor, constant: -1.5),
            ])
            badgeBox.setContentHuggingPriority(.required, for: .horizontal)
            badgeBox.setContentCompressionResistancePriority(.required, for: .horizontal)
            headerViews.append(badgeBox)
        }
        headerViews.append(contentsOf: [titleLabel, timeLabel, bannerCopyButton, closeButton])

        let headerRow = NSStackView(views: headerViews)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6

        var stackViews: [NSView] = [headerRow]

        if let subtitle = notification.subtitle, !subtitle.isEmpty {
            let subtitleLabel = NSTextField(labelWithString: subtitle)
            subtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.68)
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.maximumNumberOfLines = 1
            stackViews.append(subtitleLabel)
        }

        let hasBannerBody = !notification.cleanBody.isEmpty || !(notification.sender ?? "").isEmpty
        if hasBannerBody {
            let bodyLabel = NSTextField(wrappingLabelWithString: "")
            let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
            let bodyColor = NSColor.white.withAlphaComponent(0.92)
            let attrBody = NSMutableAttributedString()
            if let sender = notification.sender, !sender.isEmpty {
                let senderColor: NSColor = (notification.priority == .mention)
                    ? (NSColor.systemOrange.blended(withFraction: 0.35, of: .white) ?? .white)
                    : NSColor(calibratedRed: 0.56, green: 0.80, blue: 1.0, alpha: 0.94)
                let senderText = notification.cleanBody.isEmpty ? sender : "\(sender): "
                attrBody.append(NSAttributedString(string: senderText, attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: senderColor,
                ]))
            }
            if !notification.cleanBody.isEmpty {
                attrBody.append(MentionHighlighter.attributedString(
                    text: notification.cleanBody,
                    baseFont: bodyFont,
                    baseColor: bodyColor
                ))
            }
            bodyLabel.attributedStringValue = attrBody
            bodyLabel.usesSingleLineMode = false
            bodyLabel.lineBreakMode = .byTruncatingTail
            bodyLabel.maximumNumberOfLines = 3
            bodyLabel.isSelectable = false
            bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            stackViews.append(bodyLabel)
        }

        if let att = notification.attachment, att.hasContent {
            let attBox = ClickableAttachmentBox(isPrimary: true)
            attBox.layer?.cornerRadius = 6

            let linkURL = att.validLinkURL

            let bar = NSView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor.fromDoorayColor(att.colorHex).cgColor
            attBox.addSubview(bar)

            var attViews: [NSView] = []
            if let displayAttTitle = ToastPanel.formattedAttachmentTitle(for: att, linkURL: linkURL) {
                let lbl = NSTextField(labelWithString: "")
                let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
                lbl.attributedStringValue = MentionHighlighter.attributedString(
                    text: displayAttTitle,
                    baseFont: titleFont,
                    baseColor: NSColor.systemBlue
                )
                lbl.lineBreakMode = .byTruncatingTail
                lbl.maximumNumberOfLines = 1
                attViews.append(lbl)
            }
            if let attText = att.text, !attText.isEmpty {
                let lbl = NSTextField(wrappingLabelWithString: "")
                let textFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
                lbl.attributedStringValue = MentionHighlighter.attributedString(
                    text: attText,
                    baseFont: textFont,
                    baseColor: NSColor.white.withAlphaComponent(0.84)
                )
                lbl.usesSingleLineMode = false
                lbl.lineBreakMode = .byTruncatingTail
                lbl.maximumNumberOfLines = 2
                lbl.isSelectable = false
                lbl.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                attViews.append(lbl)
            }

            let attStack = NSStackView(views: attViews)
            attStack.translatesAutoresizingMaskIntoConstraints = false
            attStack.orientation = .vertical
            attStack.alignment = .leading
            attStack.spacing = 2
            attBox.addSubview(attStack)

            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: attBox.leadingAnchor),
                bar.topAnchor.constraint(equalTo: attBox.topAnchor),
                bar.bottomAnchor.constraint(equalTo: attBox.bottomAnchor),
                bar.widthAnchor.constraint(equalToConstant: 3),

                attStack.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 8),
                attStack.trailingAnchor.constraint(equalTo: attBox.trailingAnchor, constant: -8),
                attStack.topAnchor.constraint(equalTo: attBox.topAnchor, constant: 5),
                attStack.bottomAnchor.constraint(equalTo: attBox.bottomAnchor, constant: -5),
            ])

            for sub in attViews {
                sub.widthAnchor.constraint(equalTo: attStack.widthAnchor).isActive = true
            }

            var attParts: [String] = []
            if let attTitle = att.title, !attTitle.isEmpty { attParts.append(attTitle) }
            if let attText = att.text, !attText.isEmpty { attParts.append(attText) }
            if linkURL != nil { attParts.append("링크 열기") }
            if !attParts.isEmpty {
                attBox.accessibilitySummary = attParts.joined(separator: ", ")
            }
            if let linkURL {
                attBox.toolTip = "클릭하여 브라우저에서 열기: \(linkURL.absoluteString)"
                attBox.onTap = { [weak self] in
                    guard let self else { return }
                    self.onOpenAttachmentLinkRequested?(self, linkURL)
                }
            }
            stackViews.append(attBox)
        }

        let textStack = NSStackView(views: stackViews)
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        effectView.addSubview(textStack)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 14),
            iconView.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 14),
            iconView.widthAnchor.constraint(equalToConstant: 38),
            iconView.heightAnchor.constraint(equalToConstant: 38),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -14),
            textStack.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 12),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: effectView.bottomAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: textStack.widthAnchor),
        ])

        for sub in stackViews where sub !== headerRow && sub !== stackViews.first {
            sub.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }

        self.contentView = cardView
    }

    func scheduleDismiss(after duration: Double) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard duration > 0, !isHovered, !isClosing else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.onDismissRequested?(self)
        }
    }

    func cancelTimer() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
    }

    private func handleHoverChanged(_ hovered: Bool) {
        isHovered = hovered
        if hovered {
            cancelTimer()
        } else {
            let dur = Preferences.shared.toastDuration
            if dur > 0 {
                scheduleDismiss(after: min(dur, 2.5))
            }
        }
    }

    func markClosing() {
        isClosing = true
        cancelTimer()
    }

    override func close() {
        cancelTimer()
        super.close()
    }
}

