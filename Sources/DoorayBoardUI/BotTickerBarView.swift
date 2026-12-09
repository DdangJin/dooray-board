import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class BotTickerBarView: AccessibleCardContainerView {
    private let hoverOverlayView = NSView()
    private var closeButton: PillActionButton!
    private let onActivate: (NSView) -> Void
    private let onDismissAll: () -> Void
    private var trackingArea: NSTrackingArea?

    public var closeButtonForTesting: PillActionButton { closeButton }

    private var isHovered = false {
        didSet {
            hoverOverlayView.layer?.backgroundColor = isHovered
                ? BoardColors.textWhite(alpha: 0.08).cgColor
                : NSColor.clear.cgColor
            layer?.backgroundColor = BoardColors.textWhite(alpha: isHovered ? 0.11 : 0.06).cgColor
            layer?.borderColor = BoardColors.textWhite(alpha: isHovered ? 0.24 : 0.13).cgColor
        }
    }

    public init(
        frame: NSRect,
        botCards: [ChannelCard],
        fontMultiplier: Double = 1.0,
        motionInput: AccessibilityMotionInput = AccessibilityMotionInput(),
        onActivate: @escaping (NSView) -> Void,
        onDismissAll: @escaping () -> Void
    ) {
        self.onActivate = onActivate
        self.onDismissAll = onDismissAll
        super.init(frame: frame)

        let totalCount = botCards.reduce(0) { $0 + $1.messages.count }
        self.accessibilitySummary = "봇 및 뉴스 알림 \(botCards.count)개 대화방, 총 \(totalCount)건"

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.backgroundColor = BoardColors.textWhite(alpha: 0.06).cgColor
        layer?.borderColor = BoardColors.textWhite(alpha: 0.13).cgColor
        toolTip = "클릭하여 봇/뉴스 알림 목록 보기 (우클릭: 모두 비우기)"

        let badgeContainer = NSView()
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.backgroundColor = BoardColors.textWhite(alpha: 0.16).cgColor
        badgeContainer.layer?.cornerRadius = 6

        let mult = CGFloat(fontMultiplier)
        let badgeLabel = NSTextField(labelWithString: "BOT \(totalCount)건")
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: round(10 * mult), weight: .bold)
        badgeLabel.textColor = BoardColors.textWhite(alpha: 0.90)
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeContainer.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -6),
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 2),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -2),
        ])
        badgeContainer.setContentHuggingPriority(.required, for: .horizontal)
        badgeContainer.setContentCompressionResistancePriority(.required, for: .horizontal)

        let summaryParts = botCards.prefix(4).map { card -> String in
            let latest = card.messages.first
            let snippet = (latest?.cleanBody ?? "").replacingOccurrences(of: "\n", with: " ")
            let attTitle = (latest?.attachment?.title ?? "").replacingOccurrences(of: "\n", with: " ")
            if !attTitle.isEmpty && !snippet.isEmpty {
                return "[\(card.title)] \(snippet) — \(attTitle)"
            }
            if !attTitle.isEmpty {
                return "[\(card.title)] \(attTitle)"
            }
            if snippet.isEmpty { return "[\(card.title)]" }
            return "[\(card.title)] \(snippet)"
        }
        let summaryText = summaryParts.joined(separator: "   ·   ")

        let summaryLabel = NSTextField(labelWithString: summaryText)
        summaryLabel.font = NSFont.systemFont(ofSize: round(12.5 * mult), weight: .regular)
        summaryLabel.textColor = BoardColors.textWhite(alpha: 0.76)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton = PillActionButton(
            leadingSymbol: "xmark",
            iconSize: round(10 * mult),
            height: round(22 * mult),
            horizontalPadding: 6,
            cornerRadius: round(11 * mult),
            baseAlpha: 0.12,
            hoverAlpha: 0.26,
            borderAlpha: 0.22,
            toolTip: "봇/뉴스 알림 모두 비우기",
            onTap: { [weak self] in
                self?.onDismissAll()
            }
        )

        let row = NSStackView(views: [badgeContainer, summaryLabel, closeButton])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10

        var rowHost: NSView = self
        #if canImport(FoundationModels)
        if !motionInput.reduceTransparency, #available(macOS 26.0, *) {
            let surface = GlassSurfaceFactory.makeSurface(
                frame: bounds,
                cornerRadius: 10,
                tintColor: NSColor.black.withAlphaComponent(0.28),
                reduceTransparency: false
            )
            addSubview(surface.container)
            rowHost = surface.contentHost
        }
        #else
        _ = motionInput
        #endif

        hoverOverlayView.translatesAutoresizingMaskIntoConstraints = false
        hoverOverlayView.wantsLayer = true
        hoverOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        rowHost.addSubview(hoverOverlayView)
        rowHost.addSubview(row)

        NSLayoutConstraint.activate([
            hoverOverlayView.leadingAnchor.constraint(equalTo: rowHost.leadingAnchor),
            hoverOverlayView.trailingAnchor.constraint(equalTo: rowHost.trailingAnchor),
            hoverOverlayView.topAnchor.constraint(equalTo: rowHost.topAnchor),
            hoverOverlayView.bottomAnchor.constraint(equalTo: rowHost.bottomAnchor),

            row.leadingAnchor.constraint(equalTo: rowHost.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: rowHost.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: rowHost.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func syncHoverFromCursor() {
        let inside = isCursorInsideVisibleRect()
        if isHovered != inside {
            isHovered = inside
        }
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
    }

    override public func accessibilityPerformPress() -> Bool {
        onActivate(self)
        return true
    }

    override public func mouseDown(with event: NSEvent) {}

    override public func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        if closeRect.contains(pt) {
            return
        }
        if bounds.contains(pt) {
            onActivate(self)
        }
    }

    override public func rightMouseDown(with event: NSEvent) {}

    override public func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismissAll()
        }
    }
}
