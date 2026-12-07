import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class BannerPanel: NonActivatingOverlayPanel {
    public private(set) var notification: DoorayNotification
    public private(set) var cardSize: NSSize

    private var settings: SettingsSnapshot
    private let mentionMatcher: any MentionRangeMatching
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let presenter: any BannerPresenterProtocol

    private let dismissTimer = MainActorTimerBox()
    private weak var copyButton: PillActionButton?
    private let copyFeedbackWorkItem = WorkItemBox()
    private var isHovered = false
    private var isClosing = false

    public var isCopyFeedbackPendingForTesting: Bool { copyFeedbackWorkItem.isPending }
    public var hasDismissTimerForTesting: Bool { dismissTimer.isRunning }
    public func triggerCopyForTesting() { copyNotificationPayload() }
    public func setHoveredForTesting(_ hovered: Bool) { handleHoverChanged(hovered) }

    public var onDismissRequested: ((BannerPanel) -> Void)?
    public var onActivateRequested: ((BannerPanel, Bool) -> Void)?
    public var onOpenAttachmentLinkRequested: ((BannerPanel, URL) -> Void)?

    public static let cardWidth: CGFloat = 360
    private static let minCardHeight: CGFloat = 78
    private static let maxCardHeight: CGFloat = 224

    public init(
        notification: DoorayNotification,
        settings: SettingsSnapshot = SettingsSnapshot(),
        mentionMatcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        presenter: any BannerPresenterProtocol = DefaultBannerPresenter()
    ) {
        self.notification = notification
        self.settings = settings
        self.mentionMatcher = mentionMatcher
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.presenter = presenter
        let calculatedHeight = BannerPanel.measureHeight(for: notification)
        self.cardSize = NSSize(width: BannerPanel.cardWidth, height: calculatedHeight)

        super.init(contentRect: NSRect(origin: .zero, size: self.cardSize))

        self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        self.level = .statusBar
        self.hasShadow = true
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false

        buildUI()
    }

    deinit {
        dismissTimer.invalidate()
        copyFeedbackWorkItem.cancel()
    }

    public func updateSharingType(hideFromScreenSharing: Bool) {
        settings.hideFromScreenSharing = hideFromScreenSharing
        sharingType = hideFromScreenSharing ? .none : .readOnly
    }

    public func updateSettings(_ newSettings: SettingsSnapshot) {
        self.settings = newSettings
        updateSharingType(hideFromScreenSharing: newSettings.hideFromScreenSharing)
        update(with: notification, settings: newSettings)
        scheduleDismiss(after: newSettings.toastDuration)
    }

    public func update(with notification: DoorayNotification, settings: SettingsSnapshot? = nil) {
        if let settings {
            self.settings = settings
            self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        }
        copyFeedbackWorkItem.cancel()
        self.notification = notification
        let newHeight = BannerPanel.measureHeight(for: notification)
        let oldFrame = self.frame
        self.cardSize = NSSize(width: BannerPanel.cardWidth, height: newHeight)
        buildUI()
        let deltaH = newHeight - oldFrame.height
        let newY = (self.settings.bannerPosition == .bottomRight)
            ? oldFrame.origin.y
            : oldFrame.origin.y - deltaH
        let updatedFrame = NSRect(
            x: oldFrame.origin.x,
            y: newY,
            width: BannerPanel.cardWidth,
            height: newHeight
        )
        setFrame(updatedFrame, display: true)

        let insideUpdated = updatedFrame.contains(NSEvent.mouseLocation)
        if isHovered != insideUpdated {
            handleHoverChanged(insideUpdated)
        }
    }

    public func scheduleDismiss(after duration: Double) {
        dismissTimer.invalidate()
        guard duration > 0, !isHovered, !isClosing else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onDismissRequested?(self)
            }
        }
        dismissTimer.set(timer)
    }

    public func cancelDismissTimer() {
        dismissTimer.invalidate()
    }

    public func cancelTimer() {
        cancelDismissTimer()
        copyFeedbackWorkItem.cancel()
    }

    public func markClosing() {
        isClosing = true
        ignoresMouseEvents = true
        cancelTimer()
    }

    public func syncHoverFromCursor() {
        let inside = NSPointInRect(NSEvent.mouseLocation, self.frame)
        if isHovered != inside {
            handleHoverChanged(inside)
        }
    }

    override public func close() {
        cancelTimer()
        super.close()
    }

    // MARK: - Measurement & Layout Helpers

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

    public static func measureHeight(for notification: DoorayNotification) -> CGFloat {
        let textWidth = cardWidth - 14 - 38 - 12 - 14
        var contentHeight: CGFloat = 14 + 20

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

        contentHeight += 14
        return min(max(contentHeight, minCardHeight), maxCardHeight)
    }

    private func buildUI() {
        let rootRect = NSRect(origin: .zero, size: cardSize)
        let viewState = presenter.buildViewState(notification: notification, settings: settings)
        let motionInput = motionInputProvider()
        let mentionBuilder = MentionAttributedTextBuilder(
            matcher: mentionMatcher,
            rule: MentionRule(
                keywords: settings.mentionKeywords,
                includeChannelMention: settings.includeChannelMention
            )
        )

        let cardView = BannerCardView(frame: rootRect)
        cardView.wantsLayer = true
        cardView.accessibilitySummary = viewState.accessibilityLabel
        cardView.onActivate = { [weak self] optionPressed in
            guard let self, !self.isClosing else { return }
            self.onActivateRequested?(self, optionPressed)
        }
        cardView.onDismiss = { [weak self] in
            guard let self, !self.isClosing else { return }
            self.onDismissRequested?(self)
        }
        cardView.onHoverChanged = { [weak self] hovered in
            self?.handleHoverChanged(hovered)
        }

        let priorityTint: NSColor?
        switch notification.priority {
        case .mention:
            priorityTint = NSColor.systemOrange.withAlphaComponent(0.14)
        case .dm:
            priorityTint = NSColor.systemBlue.withAlphaComponent(0.12)
        case .group, .bot:
            priorityTint = nil
        }

        let surface = GlassSurfaceFactory.makeSurface(
            frame: rootRect,
            cornerRadius: 16,
            tintColor: priorityTint,
            reduceTransparency: motionInput.reduceTransparency,
            fallbackMaterial: .hudWindow
        )
        let container = surface.container
        let contentHost = surface.contentHost
        container.wantsLayer = true
        container.layer?.cornerRadius = 16
        container.layer?.masksToBounds = true
        switch notification.priority {
        case .mention:
            container.layer?.borderWidth = 1.6
            container.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
        case .dm:
            container.layer?.borderWidth = 1.4
            container.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.82).cgColor
        case .group, .bot:
            container.layer?.borderWidth = 1.0
            container.layer?.borderColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.34 : 0.18).cgColor
        }
        cardView.addSubview(container)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = BoardFormatters.doorayAppIcon(size: NSSize(width: 38, height: 38))
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 9
        iconView.layer?.masksToBounds = true
        contentHost.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: notification.title)
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = BoardColors.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let timeText = notification.isTest
            ? "테스트"
            : BoardFormatters.formatTime(notification.deliveredDate, calendar: .autoupdatingCurrent)
        let timeLabel = NSTextField(labelWithString: timeText)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = BoardColors.textWhite(alpha: 0.65)
        timeLabel.toolTip = BoardFormatters.formatFullDateTime(notification.deliveredDate, calendar: .autoupdatingCurrent)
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
                guard let self, !self.isClosing else { return }
                self.copyNotificationPayload()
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
                guard let self, !self.isClosing else { return }
                self.onDismissRequested?(self)
            }
        )
        cardView.actionButtons = [bannerCopyButton, closeButton]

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
            badgeLbl.textColor = BoardColors.textPrimary
            badgeLbl.setContentHuggingPriority(.required, for: .horizontal)
            badgeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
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
        headerRow.distribution = .fill
        headerRow.spacing = 6

        var stackViews: [NSView] = [headerRow]

        if let subtitle = notification.subtitle, !subtitle.isEmpty {
            let subtitleLabel = NSTextField(labelWithString: subtitle)
            subtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            subtitleLabel.textColor = BoardColors.textWhite(alpha: 0.68)
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.maximumNumberOfLines = 1
            subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stackViews.append(subtitleLabel)
        }

        let hasBannerBody = !notification.cleanBody.isEmpty || !(notification.sender ?? "").isEmpty
        if hasBannerBody {
            let bodyLabel = NSTextField(wrappingLabelWithString: "")
            let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
            let bodyColor = BoardColors.textWhite(alpha: 0.92)
            let attrBody = NSMutableAttributedString()
            if let sender = notification.sender, !sender.isEmpty {
                let senderColor = BoardColors.senderColor(priority: notification.priority, isPrimary: true)
                let senderText = notification.cleanBody.isEmpty ? sender : "\(sender): "
                attrBody.append(NSAttributedString(string: senderText, attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: senderColor,
                ]))
            }
            if !notification.cleanBody.isEmpty {
                attrBody.append(mentionBuilder.attributedString(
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
            bar.layer?.backgroundColor = BoardColors.doorayAccent(from: att.colorHex).cgColor
            attBox.addSubview(bar)

            var attViews: [NSView] = []
            if let displayAttTitle = BannerPanel.formattedAttachmentTitle(for: att, linkURL: linkURL) {
                let lbl = NSTextField(labelWithString: "")
                let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
                lbl.attributedStringValue = mentionBuilder.attributedString(
                    text: displayAttTitle,
                    baseFont: titleFont,
                    baseColor: BoardColors.attachmentTitle(isPrimary: true)
                )
                lbl.lineBreakMode = .byTruncatingTail
                lbl.maximumNumberOfLines = 1
                lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                attViews.append(lbl)
            }
            if let attText = att.text, !attText.isEmpty {
                let lbl = NSTextField(wrappingLabelWithString: "")
                let textFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
                lbl.attributedStringValue = mentionBuilder.attributedString(
                    text: attText,
                    baseFont: textFont,
                    baseColor: BoardColors.textWhite(alpha: 0.84)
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
                    guard let self, !self.isClosing else { return }
                    self.onOpenAttachmentLinkRequested?(self, linkURL)
                }
                cardView.attachmentBoxes.append(attBox)
            }
            stackViews.append(attBox)
        }

        let textStack = NSStackView(views: stackViews)
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        contentHost.addSubview(textStack)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 14),
            iconView.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 14),
            iconView.widthAnchor.constraint(equalToConstant: 38),
            iconView.heightAnchor.constraint(equalToConstant: 38),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -14),
            textStack.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 12),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: contentHost.bottomAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: textStack.widthAnchor),
        ])

        for sub in stackViews where sub !== headerRow && sub !== stackViews.first {
            sub.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }

        self.contentView = cardView
    }

    private func copyNotificationPayload() {
        let item = notification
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
        copyFeedbackWorkItem.cancel()
        let animated = !MotionPolicy.shouldReduceMotion(input: motionInputProvider())
        copyButton?.setLeadingSymbol("checkmark", animated: animated)
        let restore = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let restoreAnimated = !MotionPolicy.shouldReduceMotion(input: self.motionInputProvider())
                self.copyButton?.setLeadingSymbol("doc.on.doc", animated: restoreAnimated)
            }
        }
        copyFeedbackWorkItem.replace(with: restore)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: restore)
    }

    private func handleHoverChanged(_ hovered: Bool) {
        isHovered = hovered
        if hovered {
            cancelDismissTimer()
        } else {
            let dur = settings.toastDuration
            if dur > 0 {
                scheduleDismiss(after: min(dur, 2.5))
            }
        }
    }
}
