import AppKit
import Foundation

// MARK: - Shared Hover & Tracking Area Helpers

@MainActor
extension NSView {
    func isCursorInsideVisibleRect() -> Bool {
        guard let win = window else { return false }
        let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let localPt = convert(winPt, from: nil)
        return visibleRect.contains(localPt)
    }

    func reinstallHoverTrackingArea(_ existing: inout NSTrackingArea?, active: Bool = true) -> Bool {
        if let current = existing {
            removeTrackingArea(current)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        let inside = active && isCursorInsideVisibleRect()
        if inside {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        existing = area
        return inside
    }
}

// MARK: - Interactive Controls for Non-Activating Overlay Panels

@MainActor
public final class PillActionButton: NSView {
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

    public var onTap: (() -> Void)?

    public init(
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
        stack.setHuggingPriority(NSLayoutConstraint.Priority(990), for: .horizontal)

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

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setTitle(_ text: String?, toolTip: String? = nil) {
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

    public func setLeadingSymbol(_ symbolName: String, animated: Bool = false) {
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: buttonIconSize, weight: .semibold)
            let configured = img.withSymbolConfiguration(cfg) ?? img
            if animated {
                leadingImageView.setSymbolImage(configured, contentTransition: .replace)
            } else {
                leadingImageView.image = configured
            }
        }
    }

    public func triggerSymbolBounce(reduceMotion: Bool) {
        guard !reduceMotion else { return }
        leadingImageView.addSymbolEffect(.bounce)
    }

    public func syncHoverFromCursor() {
        let inside = isCursorInsideVisibleRect()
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

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea)
        if isHovered != inside {
            isHovered = inside
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override public func viewDidHide() {
        super.viewDidHide()
        isHovered = false
        isPressed = false
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .button }

    override public func accessibilityLabel() -> String? {
        let text = titleLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let digitsOnly = !text.isEmpty && text.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        if text.isEmpty || digitsOnly {
            return toolTip ?? (text.isEmpty ? nil : text)
        }
        return text
    }

    override public func accessibilityHelp() -> String? { toolTip }

    override public func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override public func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override public func mouseUp(with event: NSEvent) {
        isPressed = false
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap?()
        }
    }
}

@MainActor
public final class ClickableAttachmentBox: NSView {
    private let isPrimary: Bool
    private var trackingArea: NSTrackingArea?
    public var accessibilitySummary: String?

    private var isHovered = false {
        didSet { updateAppearance() }
    }

    public var onTap: (() -> Void)? {
        didSet {
            if onTap == nil {
                isHovered = false
            }
            window?.invalidateCursorRects(for: self)
            updateAppearance()
        }
    }

    public init(isPrimary: Bool) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        updateAppearance()
    }

    @available(*, unavailable)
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

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func isAccessibilityElement() -> Bool { onTap != nil }
    override public func accessibilityRole() -> NSAccessibility.Role? { onTap != nil ? .link : nil }
    override public func accessibilityLabel() -> String? { accessibilitySummary ?? toolTip }

    override public func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        if onTap != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea, active: onTap != nil)
        if isHovered != inside {
            isHovered = inside
        }
    }

    public func syncHoverFromCursor() {
        let inside = (onTap != nil) && isCursorInsideVisibleRect()
        if isHovered != inside {
            isHovered = inside
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if onTap != nil { isHovered = true }
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override public func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override public func mouseDown(with event: NSEvent) {
        if onTap == nil {
            super.mouseDown(with: event)
        }
    }

    override public func mouseUp(with event: NSEvent) {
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

@MainActor
public final class ClickablePillView: NSView {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateHoverBorder() }
    }

    public var onTap: (() -> Void)? {
        didSet {
            if onTap == nil {
                isHovered = false
            }
            window?.invalidateCursorRects(for: self)
            updateHoverBorder()
        }
    }

    private func updateHoverBorder() {
        wantsLayer = true
        if onTap != nil && isHovered {
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        } else {
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func isAccessibilityElement() -> Bool { onTap != nil }
    override public func accessibilityRole() -> NSAccessibility.Role? { onTap != nil ? .button : nil }

    override public func accessibilityLabel() -> String? {
        if let lbl = subviews.compactMap({ $0 as? NSTextField }).first {
            let text = lbl.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return toolTip
    }

    override public func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        if onTap != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea, active: onTap != nil)
        if isHovered != inside {
            isHovered = inside
        }
    }

    public func syncHoverFromCursor() {
        let inside = (onTap != nil) && isCursorInsideVisibleRect()
        if isHovered != inside {
            isHovered = inside
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if onTap != nil { isHovered = true }
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override public func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override public func mouseDown(with event: NSEvent) {
        if onTap == nil {
            super.mouseDown(with: event)
        }
    }

    override public func mouseUp(with event: NSEvent) {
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

@MainActor
public class HoverTrackingHeaderView: NSView {
    public var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    public private(set) var isHovered = false

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public func syncHoverFromCursor() {
        let inside = isCursorInsideVisibleRect()
        if isHovered != inside {
            isHovered = inside
            onHoverChanged?(inside)
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea)
        if isHovered != inside {
            isHovered = inside
            onHoverChanged?(inside)
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        onHoverChanged?(true)
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        onHoverChanged?(false)
    }

    override public func viewDidHide() {
        super.viewDidHide()
        if isHovered {
            isHovered = false
            onHoverChanged?(false)
        }
    }
}

public final class FlippedView: NSView {
    override public var isFlipped: Bool { true }
}
