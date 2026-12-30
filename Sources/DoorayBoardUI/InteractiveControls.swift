import AppKit
import DoorayBoardCore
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
        if !active {
            if let current = existing {
                removeTrackingArea(current)
                existing = nil
            }
            return false
        }
        if let current = existing, current.options.contains(.inVisibleRect) {
            return isCursorInsideVisibleRect()
        }
        if let current = existing {
            removeTrackingArea(current)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        let inside = isCursorInsideVisibleRect()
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
public final class PillActionButton: NSView, DragYieldingControl {
    private let stack = NSStackView()
    private let leadingImageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingImageView = NSImageView()

    private let baseAlpha: CGFloat
    private let hoverAlpha: CGFloat
    private let borderAlpha: CGFloat
    private let buttonFontSize: CGFloat
    private var buttonIconSize: CGFloat
    private var currentSymbolName: String?
    private var trackingArea: NSTrackingArea?

    private var isHovered = false {
        didSet { updateColors() }
    }
    private var isPressed = false {
        didSet {
            if !isPressed {
                pendingPointerTap = nil
                pressOrigin = nil
            }
            updateColors()
        }
    }
    private var accentTintColor: NSColor?
    private var heightConstraint: NSLayoutConstraint?

    public var title: String { titleLabel.isHidden ? "" : titleLabel.stringValue }
    public var leadingSymbolNameForTesting: String? { currentSymbolName }

    public var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                isHovered = false
                isPressed = false
            }
            window?.invalidateCursorRects(for: self)
            updateColors()
        }
    }

    public var onTap: (() -> Void)?
    var performValidatedTap: (() -> Bool)?
    var makePointerTap: (() -> (NSEvent.ModifierFlags) -> Void)?
    private var pendingPointerTap: ((NSEvent.ModifierFlags) -> Void)?
    private(set) var pressOrigin: NSPoint?
    private var hasYieldedPress = false
    var canPerformAction: (() -> Bool)?
    private var canPress: Bool { isEnabled && (canPerformAction?() ?? true) }

    func cancelPress() {
        if isPressed { isPressed = false }
    }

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
        self.currentSymbolName = leadingSymbol
        self.onTap = onTap
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 1.0
        layer?.masksToBounds = true
        self.toolTip = toolTip

        // VoiceOver must land on the pressable button, not its decorative symbol or title.
        leadingImageView.setAccessibilityElement(false)
        trailingImageView.setAccessibilityElement(false)
        titleLabel.setAccessibilityElement(false)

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

        let hc = heightAnchor.constraint(equalToConstant: height)
        self.heightConstraint = hc
        NSLayoutConstraint.activate([
            hc,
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
        guard currentSymbolName != symbolName || leadingImageView.image == nil else { return }
        currentSymbolName = symbolName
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

    public func setAccentTint(_ color: NSColor?) {
        guard accentTintColor != color else { return }
        accentTintColor = color
        updateColors()
    }

    public func updateHeight(_ height: CGFloat, iconSize: CGFloat) {
        let sizeChanged = abs(buttonIconSize - iconSize) > 0.01
        buttonIconSize = iconSize
        if let hc = heightConstraint, abs(hc.constant - height) > 0.01 {
            hc.constant = height
            layer?.cornerRadius = round(height / 2)
        }
        if sizeChanged, let currentImg = leadingImageView.image {
            let cfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .semibold)
            leadingImageView.image = currentImg.withSymbolConfiguration(cfg) ?? currentImg
        }
    }

    public var hasAccentTintForTesting: Bool { accentTintColor != nil }

    public func syncHoverFromCursor() {
        let inside = isCursorInsideVisibleRect()
        if isHovered != inside {
            isHovered = inside
        }
    }

    private func updateColors() {
        guard isEnabled else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(max(0.06, baseAlpha * 0.65)).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(borderAlpha * 0.55).cgColor
            alphaValue = 0.55
            return
        }
        if alphaValue != 1.0 {
            alphaValue = 1.0
        }
        let bgAlpha: CGFloat
        if isPressed {
            bgAlpha = min(1.0, max(hoverAlpha, baseAlpha) + 0.12)
        } else {
            bgAlpha = isHovered ? hoverAlpha : baseAlpha
        }
        if let accentTintColor {
            let fillAlpha = isPressed ? min(1.0, hoverAlpha + 0.14) : (isHovered ? min(1.0, hoverAlpha + 0.08) : max(0.28, baseAlpha))
            layer?.backgroundColor = accentTintColor.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = accentTintColor.withAlphaComponent(min(1.0, borderAlpha + 0.25)).cgColor
        } else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(
                (isHovered || isPressed) ? min(1.0, borderAlpha + 0.16) : borderAlpha
            ).cgColor
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea, active: isEnabled)
        if isHovered != inside {
            isHovered = inside
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled else { return }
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
        if canPress {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .button }
    override public func isAccessibilityEnabled() -> Bool { canPress }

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
        performTap()
    }

    @discardableResult
    private func performTap() -> Bool {
        guard isEnabled else { return false }
        if let performValidatedTap { return performValidatedTap() }
        guard canPress, let onTap else { return false }
        onTap()
        return true
    }

    func yieldPress() {
        isPressed = false
        hasYieldedPress = true
    }

    override public func mouseDown(with event: NSEvent) {
        hasYieldedPress = false
        guard canPress else { return }
        pendingPointerTap = makePointerTap?()
        isPressed = true
        pressOrigin = event.locationInWindow
    }

    override public func mouseUp(with event: NSEvent) {
        if hasYieldedPress {
            hasYieldedPress = false
            super.mouseUp(with: event)
            return
        }
        let wasPressed = isPressed
        let pointerTap = pendingPointerTap
        isPressed = false
        guard wasPressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        if let pointerTap {
            guard canPress else { return }
            pointerTap(event.modifierFlags)
        } else {
            performTap()
        }
    }
}

/// A control that gives up its press once the pointer drags the banner beneath it.
@MainActor
protocol DragYieldingControl: NSView {
    /// Where the current press began, in window coordinates.
    var pressOrigin: NSPoint? { get }
    /// Ends the press without an action. The rest of the drag goes up the responder chain.
    func yieldPress()
}

@MainActor
public final class ClickableAttachmentBox: NSView, DragYieldingControl {
    private let isPrimary: Bool
    private var trackingArea: NSTrackingArea?
    private var isPressed = false { didSet { if !isPressed { pressOrigin = nil } } }
    private(set) var pressOrigin: NSPoint?
    private var hasYieldedPress = false
    public var accessibilitySummary: String?

    private var isHovered = false {
        didSet { updateAppearance() }
    }

    public var onTap: (() -> Void)? {
        didSet {
            // A reused attachment must not complete a press made on its old action.
            isPressed = false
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
    override public func accessibilityHelp() -> String? { toolTip }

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
        isPressed = false
    }

    func yieldPress() {
        isPressed = false
        hasYieldedPress = true
    }

    override public func mouseDown(with event: NSEvent) {
        hasYieldedPress = false
        if onTap == nil {
            super.mouseDown(with: event)
        } else {
            isPressed = true
            pressOrigin = event.locationInWindow
        }
    }

    override public func mouseUp(with event: NSEvent) {
        if hasYieldedPress {
            hasYieldedPress = false
            super.mouseUp(with: event)
            return
        }
        let wasPressed = isPressed
        isPressed = false
        if let onTap {
            guard wasPressed else { return }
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
    private var isPressed = false
    private var isHovered = false {
        didSet { updateHoverBorder() }
    }
    public var accessibilityTitleOverride: String?

    public var onTap: (() -> Void)? {
        didSet {
            let hadTap = (oldValue != nil)
            let hasTap = (onTap != nil)
            if !hasTap {
                isHovered = false
            }
            if hadTap != hasTap {
                window?.invalidateCursorRects(for: self)
            }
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
    override public func accessibilityHelp() -> String? { toolTip }

    override public func accessibilityLabel() -> String? {
        if let override = accessibilityTitleOverride, !override.isEmpty {
            return override
        }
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
        isPressed = false
    }

    override public func mouseDown(with event: NSEvent) {
        if onTap == nil {
            super.mouseDown(with: event)
        } else {
            isPressed = true
        }
    }

    override public func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        if let onTap {
            guard wasPressed else { return }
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

// MARK: - Control Center-Style Toggle Tile & Segmented Pill Control

@MainActor
public final class QuickControlTile: NSView {
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?

    private var isActive: Bool
    private var isEnabled: Bool
    private var accentColor: NSColor
    private var increaseContrast: Bool
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }

    public var tileTitleText: String { titleLabel.stringValue }
    public var tileSubtitleText: String { subtitleLabel.stringValue }
    public let symbolNameForTesting: String
    public var accentColorForTesting: NSColor { accentColor }
    public var onTap: (() -> Void)?

    public init(
        title: String,
        subtitle: String,
        symbolName: String,
        isActive: Bool,
        isEnabled: Bool = true,
        accentColor: NSColor = .systemBlue,
        increaseContrast: Bool = false,
        toolTip: String? = nil,
        onTap: (() -> Void)? = nil
    ) {
        self.isActive = isActive
        self.isEnabled = isEnabled
        self.accentColor = accentColor
        self.increaseContrast = increaseContrast
        self.symbolNameForTesting = symbolName
        self.onTap = onTap
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 1.0
        layer?.masksToBounds = true
        self.toolTip = toolTip

        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 14
        iconBadge.layer?.masksToBounds = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(cfg) ?? img
        }
        iconBadge.addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.stringValue = subtitle
        subtitleLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconBadge)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 54),

            iconBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 28),
            iconBadge.heightAnchor.constraint(equalToConstant: 28),

            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func triggerTapForTesting() {
        guard isEnabled else { return }
        onTap?()
    }

    private func updateAppearance() {
        alphaValue = isEnabled ? 1.0 : 0.48
        let contrastBoost: CGFloat = increaseContrast ? 0.12 : 0
        if isActive {
            let bgAlpha: CGFloat = isPressed ? 0.42 : (isHovered ? 0.34 : 0.26)
            layer?.backgroundColor = accentColor.withAlphaComponent(min(1.0, bgAlpha + contrastBoost)).cgColor
            layer?.borderColor = accentColor.withAlphaComponent(min(1.0, (isHovered ? 0.85 : 0.62) + contrastBoost)).cgColor
            iconBadge.layer?.backgroundColor = accentColor.withAlphaComponent(0.90).cgColor
            iconView.contentTintColor = NSColor.white
            titleLabel.textColor = NSColor.white
            subtitleLabel.textColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.90 : 0.78)
        } else {
            let bgAlpha: CGFloat = isPressed ? 0.20 : (isHovered ? 0.15 : 0.09)
            layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(
                min(1.0, (isHovered ? 0.28 : 0.14) + contrastBoost)
            ).cgColor
            iconBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            iconView.contentTintColor = NSColor.white.withAlphaComponent(0.90)
            titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
            subtitleLabel.textColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.76 : 0.56)
        }
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea, active: isEnabled)
        if isHovered != inside { isHovered = inside }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled { isHovered = true }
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

    override public func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
    }

    override public func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed, isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap?()
        }
    }

    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .button }
    override public func isAccessibilityEnabled() -> Bool { isEnabled }
    override public func accessibilityValue() -> Any? { isActive ? "켜짐" : "꺼짐" }
    override public func accessibilityLabel() -> String? {
        let sub = subtitleLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return sub.isEmpty ? titleLabel.stringValue : "\(titleLabel.stringValue), \(sub)"
    }
    override public func accessibilityHelp() -> String? { toolTip }
    override public func accessibilityPerformPress() -> Bool {
        guard isEnabled, let onTap else { return false }
        onTap()
        return true
    }
}

@MainActor
public final class SegmentedPillControl: NSView {
    public struct Segment {
        public let title: String
        public let isSelected: Bool
        public let toolTip: String?
        public let onSelect: () -> Void

        public init(title: String, isSelected: Bool, toolTip: String? = nil, onSelect: @escaping () -> Void) {
            self.title = title
            self.isSelected = isSelected
            self.toolTip = toolTip
            self.onSelect = onSelect
        }
    }

    private final class SegmentItemView: NSView {
        private let label = NSTextField(labelWithString: "")
        private var trackingArea: NSTrackingArea?
        private let isSelected: Bool
        private let increaseContrast: Bool
        private let onSelect: () -> Void
        private var isHovered = false { didSet { updateAppearance() } }
        private var isPressed = false { didSet { updateAppearance() } }

        init(segment: Segment, increaseContrast: Bool) {
            self.isSelected = segment.isSelected
            self.increaseContrast = increaseContrast
            self.onSelect = segment.onSelect
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            wantsLayer = true
            layer?.cornerRadius = 6
            layer?.masksToBounds = true
            self.toolTip = segment.toolTip

            label.stringValue = segment.title
            label.font = NSFont.systemFont(ofSize: 11, weight: segment.isSelected ? .semibold : .medium)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            updateAppearance()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func updateAppearance() {
            if isSelected {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(increaseContrast ? 0.85 : 0.70).cgColor
                label.textColor = NSColor.white
            } else if isPressed {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
                label.textColor = NSColor.white.withAlphaComponent(0.95)
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
                label.textColor = NSColor.white.withAlphaComponent(0.90)
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                label.textColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.82 : 0.66)
            }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .pointingHand)
        }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            let inside = reinstallHoverTrackingArea(&trackingArea)
            if isHovered != inside { isHovered = inside }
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
        override func mouseDown(with event: NSEvent) { isPressed = true }
        override func mouseUp(with event: NSEvent) {
            let wasPressed = isPressed
            isPressed = false
            guard wasPressed else { return }
            let pt = convert(event.locationInWindow, from: nil)
            if bounds.contains(pt) { onSelect() }
        }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
        override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
        override func accessibilityLabel() -> String? { label.stringValue }
        override func accessibilityHelp() -> String? { toolTip }
        override func accessibilityPerformPress() -> Bool {
            onSelect()
            return true
        }
    }

    public init(segments: [Segment], increaseContrast: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.14 : 0.08).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.24 : 0.12).cgColor

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 2
        for seg in segments {
            stack.addArrangedSubview(SegmentItemView(segment: seg, increaseContrast: increaseContrast))
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override public func isAccessibilityElement() -> Bool { false }
    override public func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
}

/// `−` / `NN%` / `+` font-scale control for overlay panels; the centre segment resets to the default percent.
/// VoiceOver sees one adjustable slider (`글자 크기 NN%`) instead of three buttons.
@MainActor
public final class FontScaleStepperControl: NSView {
    public enum Part {
        case decrement
        case reset
        case increment
    }

    private final class PartView: NSView {
        let label = NSTextField(labelWithString: "")
        private var trackingArea: NSTrackingArea?
        private let increaseContrast: Bool
        private let isEmphasized: Bool
        private let isActionable: Bool
        private let onTap: () -> Void
        private var isHovered = false { didSet { updateAppearance() } }
        private var isPressed = false { didSet { updateAppearance() } }

        init(title: String, toolTip: String, isEmphasized: Bool, isActionable: Bool, increaseContrast: Bool, onTap: @escaping () -> Void) {
            self.increaseContrast = increaseContrast
            self.isEmphasized = isEmphasized
            self.isActionable = isActionable
            self.onTap = onTap
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            wantsLayer = true
            layer?.cornerRadius = 6
            layer?.masksToBounds = true
            self.toolTip = toolTip

            label.stringValue = title
            label.font = isEmphasized
                ? NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
                : NSFont.systemFont(ofSize: 13, weight: .semibold)
            label.alignment = .center
            label.lineBreakMode = .byClipping
            label.maximumNumberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            updateAppearance()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func updateAppearance() {
            let pressedOrHovered = isActionable && (isPressed || isHovered)
            layer?.backgroundColor = pressedOrHovered
                ? NSColor.white.withAlphaComponent(isPressed ? 0.18 : 0.12).cgColor
                : NSColor.clear.cgColor
            let restAlpha: CGFloat = isEmphasized ? (increaseContrast ? 1.0 : 0.92) : (increaseContrast ? 0.86 : 0.72)
            label.textColor = NSColor.white.withAlphaComponent(isActionable || isEmphasized ? restAlpha : 0.28)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func isAccessibilityElement() -> Bool { false }
        override func resetCursorRects() {
            super.resetCursorRects()
            if isActionable { addCursorRect(bounds, cursor: .pointingHand) }
        }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            let inside = reinstallHoverTrackingArea(&trackingArea)
            if isHovered != inside { isHovered = inside }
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
        override func mouseDown(with event: NSEvent) { isPressed = isActionable }
        override func mouseUp(with event: NSEvent) {
            let wasPressed = isPressed
            isPressed = false
            guard wasPressed else { return }
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
        }
    }

    public let percent: Int
    private let onChange: (Int) -> Void
    private var partViews: [Part: PartView] = [:]

    public init(percent: Int, increaseContrast: Bool = false, onChange: @escaping (Int) -> Void) {
        self.percent = FontScale.normalized(percent)
        self.onChange = onChange
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.14 : 0.08).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.24 : 0.12).cgColor

        let decrement = PartView(
            title: "−",
            toolTip: "글자 크기 \(FontScale.stepPercent)% 줄이기",
            isEmphasized: false,
            isActionable: self.percent > FontScale.minPercent,
            increaseContrast: increaseContrast,
            onTap: { [weak self] in self?.perform(.decrement) }
        )
        let reset = PartView(
            title: FontScale.displayText(forPercent: self.percent),
            toolTip: "클릭하면 \(FontScale.displayText(forPercent: FontScale.defaultPercent))로 되돌리기",
            isEmphasized: true,
            isActionable: self.percent != FontScale.defaultPercent,
            increaseContrast: increaseContrast,
            onTap: { [weak self] in self?.perform(.reset) }
        )
        let increment = PartView(
            title: "+",
            toolTip: "글자 크기 \(FontScale.stepPercent)% 키우기",
            isEmphasized: false,
            isActionable: self.percent < FontScale.maxPercent,
            increaseContrast: increaseContrast,
            onTap: { [weak self] in self?.perform(.increment) }
        )
        partViews = [.decrement: decrement, .reset: reset, .increment: increment]

        let stack = NSStackView(views: [decrement, reset, increment])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 2
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var percentTextForTesting: String { partViews[.reset]?.label.stringValue ?? "" }

    public func partFrameForTesting(_ part: Part) -> NSRect {
        guard let view = partViews[part] else { return .zero }
        return view.convert(view.bounds, to: self)
    }

    public func simulateTapForTesting(_ part: Part) {
        perform(part)
    }

    private func target(for part: Part) -> Int {
        switch part {
        case .decrement: return FontScale.stepped(percent, by: -1)
        case .increment: return FontScale.stepped(percent, by: 1)
        case .reset: return FontScale.defaultPercent
        }
    }

    private func perform(_ part: Part) {
        let next = target(for: part)
        guard next != percent else { return }
        onChange(next)
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override public func accessibilityLabel() -> String? { "글자 크기" }
    override public func accessibilityValue() -> Any? { percent }
    override public func accessibilityValueDescription() -> String? { FontScale.accessibilityValue(forPercent: percent) }
    override public func accessibilityMinValue() -> Any? { FontScale.minPercent }
    override public func accessibilityMaxValue() -> Any? { FontScale.maxPercent }
    override public func accessibilityPerformIncrement() -> Bool {
        perform(.increment)
        return true
    }
    override public func accessibilityPerformDecrement() -> Bool {
        perform(.decrement)
        return true
    }
    override public func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "글자 크기 \(FontScale.displayText(forPercent: FontScale.defaultPercent))로 되돌리기") { [weak self] in
            self?.perform(.reset)
            return true
        }]
    }
}
