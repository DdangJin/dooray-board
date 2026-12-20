import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class BotTickerBarView: AccessibleCardContainerView {
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private var closeButton: PillActionButton!
    private var motionInput: AccessibilityMotionInput
    private var privacyModeEnabled = false
    private var onActivate: (NSView) -> Void
    private var onDismissAll: () -> Void
    private var trackingArea: NSTrackingArea?
    private var isBodyPressed = false

    public var closeButtonForTesting: PillActionButton { closeButton }
    public var summaryTextForTesting: String { summaryLabel.stringValue }
    public var layoutIssuesForTesting: [String] {
        layoutSubtreeIfNeeded()
        return LayoutAudit.clippedViews(in: self, container: self)
    }

    private var isHovered = false {
        didSet {
            updateSurfaceColors()
        }
    }

    public init(
        frame: NSRect,
        botCards: [ChannelCard],
        fontMultiplier: Double = 1.0,
        privacyModeEnabled: Bool = false,
        motionInput: AccessibilityMotionInput = AccessibilityMotionInput(),
        onActivate: @escaping (NSView) -> Void,
        onDismissAll: @escaping () -> Void
    ) {
        self.privacyModeEnabled = privacyModeEnabled
        self.motionInput = motionInput
        self.onActivate = onActivate
        self.onDismissAll = onDismissAll
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        toolTip = "클릭하여 봇/뉴스 알림 목록 보기 (우클릭: 모두 비우기)"

        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 6

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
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

        summaryLabel.textColor = BoardColors.textWhite(alpha: 0.78)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let mult = CGFloat(fontMultiplier)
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

        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        configure(
            frame: frame,
            botCards: botCards,
            fontMultiplier: fontMultiplier,
            privacyModeEnabled: privacyModeEnabled,
            motionInput: motionInput,
            onActivate: onActivate,
            onDismissAll: onDismissAll
        )
    }

    public func configure(
        frame: NSRect,
        botCards: [ChannelCard],
        fontMultiplier: Double = 1.0,
        privacyModeEnabled: Bool = false,
        motionInput: AccessibilityMotionInput = AccessibilityMotionInput(),
        onActivate: @escaping (NSView) -> Void,
        onDismissAll: @escaping () -> Void
    ) {
        if self.frame != frame {
            self.frame = frame
        }
        self.privacyModeEnabled = privacyModeEnabled
        self.motionInput = motionInput
        self.onActivate = onActivate
        self.onDismissAll = onDismissAll

        let totalCount = botCards.reduce(0) { $0 + $1.totalMessageCount }
        self.accessibilitySummary = privacyModeEnabled
            ? "봇 및 뉴스 알림 \(botCards.count)개 대화방, 총 \(totalCount)건, 내용 가림 적용됨"
            : "봇 및 뉴스 알림 \(botCards.count)개 대화방, 총 \(totalCount)건"

        let mult = CGFloat(fontMultiplier)
        badgeLabel.stringValue = "BOT \(totalCount)건"
        badgeLabel.font = NSFont.systemFont(ofSize: round(10 * mult), weight: .bold)
        closeButton.updateHeight(round(22 * mult), iconSize: round(10 * mult))

        var summaryParts = botCards.prefix(4).map { card -> String in
            let displayTitle = ConversationLabel.title(card.title, thread: card.thread, masked: privacyModeEnabled)
            if privacyModeEnabled {
                return "[\(displayTitle)] (\(card.totalMessageCount)건 · 내용 가림)"
            }
            let latest = card.messages.first
            let snippet = (latest?.cleanBody ?? "").replacingOccurrences(of: "\n", with: " ")
            let attTitle = (latest?.attachment?.title ?? "").replacingOccurrences(of: "\n", with: " ")
            if !attTitle.isEmpty && !snippet.isEmpty {
                return "[\(displayTitle)] \(snippet) — \(attTitle)"
            }
            if !attTitle.isEmpty {
                return "[\(displayTitle)] \(attTitle)"
            }
            if snippet.isEmpty { return "[\(displayTitle)]" }
            return "[\(displayTitle)] \(snippet)"
        }
        if botCards.count > 4 {
            summaryParts.append("+\(botCards.count - 4)개 더")
        }
        summaryLabel.stringValue = summaryParts.joined(separator: "   ·   ")
        summaryLabel.font = NSFont.systemFont(ofSize: round(12.5 * mult), weight: .regular)
        summaryLabel.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.90 : 0.78)
        updateSurfaceColors()
        syncHoverFromCursor()
    }

    private func updateSurfaceColors() {
        let borderAlpha: CGFloat = motionInput.increaseContrast
            ? (isHovered ? 0.40 : 0.28)
            : (isHovered ? 0.24 : 0.13)
        if motionInput.reduceTransparency {
            let opaqueWhite: CGFloat = isHovered ? 0.20 : 0.14
            layer?.backgroundColor = NSColor(calibratedWhite: opaqueWhite, alpha: 1.0).cgColor
        } else {
            let baseAlpha: CGFloat = isHovered ? 0.11 : 0.06
            layer?.backgroundColor = BoardColors.textWhite(alpha: baseAlpha).cgColor
        }
        layer?.borderColor = BoardColors.textWhite(alpha: borderAlpha).cgColor
        badgeContainer.layer?.backgroundColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.24 : 0.16).cgColor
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
        isBodyPressed = false
    }

    override public func accessibilityPerformPress() -> Bool {
        onActivate(self)
        return true
    }

    override public func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        guard bounds.contains(pt), !closeRect.contains(pt) else { return }
        isBodyPressed = true
    }

    override public func mouseUp(with event: NSEvent) {
        let wasPressed = isBodyPressed
        isBodyPressed = false
        guard wasPressed else { return }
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
