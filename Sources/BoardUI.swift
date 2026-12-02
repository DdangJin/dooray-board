import AppKit
import Foundation

// MARK: - Dedicated Always-On Board Panel

enum CardScale {
    case hero
    case large
    case medium
    case compact
    case dense

    var titleFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 30
        case .large: base = 21
        case .medium: base = 19
        case .compact: base = 16
        case .dense: base = 15
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var titleMaxLines: Int {
        return 1
    }

    var subtitleFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 18
        case .large: base = 15
        case .medium: base = 13
        case .compact: base = 12
        case .dense: base = 11
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var bodyFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 22
        case .large: base = 17
        case .medium: base = 15
        case .compact: base = 14
        case .dense: base = 13
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var bodyMaxLines: Int {
        switch self {
        case .hero: return 6
        case .large: return 7
        case .medium: return 4
        case .compact: return 4
        case .dense: return 3
        }
    }

    var timeFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 16
        case .large: base = 13
        case .medium, .compact: base = 12
        case .dense: base = 11
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var padding: CGFloat {
        switch self {
        case .hero: return 28
        case .large: return 20
        case .medium: return 16
        case .compact, .dense: return 14
        }
    }

    var stackSpacing: CGFloat {
        switch self {
        case .hero: return 12
        case .large: return 9
        case .medium: return 6
        case .compact, .dense: return 5
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private let toastShortDateTimeFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "M/d HH:mm"
    return df
}()

private func formatRelativeTime(from date: Date, now: Date = Date()) -> String {
    let diff = max(0, Int(now.timeIntervalSince(date)))
    if diff < 60 { return "방금 전" }
    if diff < 3600 { return "\(diff / 60)분 전" }
    if diff < 86400 { return "\(diff / 3600)시간 전" }
    if Calendar.current.isDateInYesterday(date) { return "어제" }
    return "\(diff / 86400)일 전"
}

private func formatCardTimeText(
    date: Date,
    priority: NotificationPriority,
    earliestHighPriorityDate: Date? = nil,
    scale: CardScale,
    isTest: Bool,
    now: Date = Date()
) -> (text: String, isOverdue: Bool) {
    let rel = formatRelativeTime(from: date, now: now)
    let sameDay = Calendar.current.isDate(date, inSameDayAs: now)
    let abs = sameDay ? toastTimeFormatter.string(from: date) : toastShortDateTimeFormatter.string(from: date)
    let overdueRef = earliestHighPriorityDate ?? date
    let elapsed = now.timeIntervalSince(overdueRef)
    let overdue = priority.isHighPriority && elapsed >= 600
    let text: String
    if isTest {
        text = (scale == .hero || scale == .large) ? "테스트 · \(rel)" : rel
    } else if scale == .hero || scale == .large {
        text = "\(abs) · \(rel)"
    } else {
        text = rel
    }
    return (text, overdue)
}

final class BoardCardView: NSView {
    private let group: ChannelCardGroup
    private let isHighlighted: Bool
    private let scale: CardScale
    private let onActivate: (Bool) -> Void
    private let onDismiss: () -> Void
    private let onMute: () -> Void
    private let onTogglePin: () -> Void
    private let onSnooze: ((TimeInterval) -> Void)?
    private let onOpenAttachmentLink: (URL) -> Void

    private var trackingArea: NSTrackingArea?
    private var copyButton: PillActionButton!
    private var snoozeButton: PillActionButton!
    private var pinButton: PillActionButton!
    private var closeButton: PillActionButton!
    private var muteButton: PillActionButton!
    private var copyFeedbackWorkItem: DispatchWorkItem?
    private var mainStackView: NSStackView?
    private var actionRowView: NSStackView?
    private let accentStripeView = NSView()
    let timeLabel = NSTextField(labelWithString: "")

    private var isHovered = false {
        didSet {
            updateAppearance()
            updateActionRowAlpha()
            applyVisualDecay(now: Date())
        }
    }

    init(
        frame: NSRect,
        group: ChannelCardGroup,
        isHighlighted: Bool,
        scale: CardScale,
        onActivate: @escaping (Bool) -> Void,
        onDismiss: @escaping () -> Void,
        onMute: @escaping () -> Void,
        onTogglePin: @escaping () -> Void,
        onSnooze: ((TimeInterval) -> Void)? = nil,
        onOpenAttachmentLink: @escaping (URL) -> Void
    ) {
        self.group = group
        self.isHighlighted = isHighlighted
        self.scale = scale
        self.onActivate = onActivate
        self.onDismiss = onDismiss
        self.onMute = onMute
        self.onTogglePin = onTogglePin
        self.onSnooze = onSnooze
        self.onOpenAttachmentLink = onOpenAttachmentLink
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        updateAppearance()
        buildContent()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        copyFeedbackWorkItem?.cancel()
    }

    func updateRelativeTime(now: Date = Date()) {
        let earliestP1Date = group.messages
            .filter { $0.priority.isHighPriority }
            .map(\.deliveredDate)
            .min()
        let info = formatCardTimeText(
            date: group.latestDate,
            priority: group.highestPriority,
            earliestHighPriorityDate: earliestP1Date,
            scale: scale,
            isTest: group.containsOnlyTest,
            now: now
        )
        timeLabel.stringValue = info.text
        timeLabel.toolTip = toastFullDateTimeFormatter.string(from: group.latestDate)
        timeLabel.textColor = info.isOverdue
            ? NSColor.systemYellow
            : NSColor.white.withAlphaComponent(0.64)
        applyVisualDecay(now: now)
    }

    private func applyVisualDecay(now: Date) {
        guard let mainStackView else { return }
        let targetAlpha: CGFloat
        if isHovered
            || group.isPinned
            || group.highestPriority.isHighPriority
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            targetAlpha = 1.0
        } else {
            let age = now.timeIntervalSince(group.latestDate)
            if age < 900 {
                targetAlpha = 1.0
            } else if age < 3600 {
                targetAlpha = 0.84
            } else {
                targetAlpha = 0.68
            }
        }
        if MotionPreferences.shouldReduceMotion || window == nil {
            mainStackView.alphaValue = targetAlpha
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                mainStackView.animator().alphaValue = targetAlpha
            }
        }
    }

    func triggerBorderPulse() {
        guard !MotionPreferences.shouldReduceMotion,
              let layer else { return }
        let baseWidth: CGFloat = baseBorderWidth()
        let anim = CABasicAnimation(keyPath: "borderWidth")
        anim.fromValue = baseWidth
        anim.toValue = 4.2
        anim.duration = 0.38
        anim.autoreverses = true
        anim.repeatCount = 3
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(anim, forKey: "priorityPulse")
    }

    private func baseBorderWidth() -> CGFloat {
        switch group.highestPriority {
        case .mention: return 1.8
        case .dm: return 1.6
        case .group: return group.isPinned ? 1.6 : (isHighlighted ? 1.4 : 1.0)
        case .bot: return group.isPinned ? 1.5 : 1.0
        }
    }

    private func updateActionRowAlpha() {
        guard let actionRowView else { return }
        let idleAlpha: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.78 : 0.42
        let targetAlpha: CGFloat = isHovered ? 1.0 : idleAlpha
        if MotionPreferences.shouldReduceMotion || window == nil {
            actionRowView.alphaValue = targetAlpha
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            actionRowView.animator().alphaValue = targetAlpha
        }
    }

    private func copyLatestPayload() {
        guard let latest = group.messages.first else { return }
        let copiedLink: Bool
        let payload: String
        if let linkURL = latest.attachment?.validLinkURL {
            payload = linkURL.absoluteString
            copiedLink = true
        } else {
            copiedLink = false
            var parts: [String] = []
            if let sender = latest.sender, !sender.isEmpty {
                parts.append(latest.cleanBody.isEmpty ? "[\(group.title)] \(sender)" : "[\(group.title)] \(sender): \(latest.cleanBody)")
            } else if !latest.cleanBody.isEmpty {
                parts.append("[\(group.title)] \(latest.cleanBody)")
            } else {
                parts.append("[\(group.title)]")
            }
            if let attTitle = latest.attachment?.title, !attTitle.isEmpty {
                parts.append(attTitle)
            }
            if let attText = latest.attachment?.text, !attText.isEmpty {
                parts.append(attText)
            }
            payload = parts.joined(separator: "\n")
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload, forType: .string)
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)

        copyFeedbackWorkItem?.cancel()
        let isCompactCopy = (scale == .compact || scale == .dense || bounds.width < 480)
        copyButton.setLeadingSymbol("checkmark")
        copyButton.setTitle(isCompactCopy ? nil : (copiedLink ? "링크 복사됨" : "복사됨"))
        let restore = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copyButton.setLeadingSymbol("doc.on.doc")
            self.copyButton.setTitle(nil)
        }
        copyFeedbackWorkItem = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: restore)
    }

    private func showSnoozeMenu() {
        let menu = NSMenu()
        let presets: [(String, TimeInterval)] = [
            ("15분 뒤 다시 알림", 15 * 60),
            ("30분 뒤 다시 알림", 30 * 60),
            ("1시간 뒤 다시 알림", 60 * 60),
            ("3시간 뒤 다시 알림", 3 * 60 * 60),
        ]
        for (title, sec) in presets {
            let item = NSMenuItem(title: title, action: #selector(cardSnoozeOptionSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sec
            menu.addItem(item)
        }
        let contextual = ContextualSnoozeHelper.options()
        if !contextual.isEmpty {
            menu.addItem(.separator())
            for entry in contextual {
                let item = NSMenuItem(title: entry.title, action: #selector(cardSnoozeOptionSelected(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.duration
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: snoozeButton.bounds.height + 6 + menu.size.height), in: snoozeButton)
        snoozeButton.syncHoverFromCursor()
        syncHoverFromCursor()
    }

    @objc private func cardSnoozeOptionSelected(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? TimeInterval, seconds > 0 else { return }
        onSnooze?(seconds)
    }

    private func updateAppearance() {
        let prio = group.highestPriority
        let contrastBoost: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.15 : 0
        layer?.borderWidth = baseBorderWidth()
        switch prio {
        case .mention:
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isHovered ? 0.22 : 0.13).cgColor
            layer?.borderColor = NSColor.systemOrange.withAlphaComponent(min(1.0, (isHovered ? 0.95 : 0.85) + contrastBoost)).cgColor
        case .dm:
            layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(isHovered ? 0.20 : 0.12).cgColor
            layer?.borderColor = NSColor.systemBlue.withAlphaComponent(min(1.0, (isHovered ? 0.95 : 0.82) + contrastBoost)).cgColor
        case .group:
            if group.isPinned {
                layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(isHovered ? 0.14 : 0.08).cgColor
                layer?.borderColor = NSColor.systemYellow.withAlphaComponent(min(1.0, (isHovered ? 0.85 : 0.58) + contrastBoost)).cgColor
            } else if isHighlighted {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.15 : 0.10).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(min(1.0, (isHovered ? 0.42 : 0.30) + contrastBoost)).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.12 : 0.08).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(min(1.0, (isHovered ? 0.26 : 0.15) + contrastBoost)).cgColor
            }
        case .bot:
            if group.isPinned {
                layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(isHovered ? 0.12 : 0.065).cgColor
                layer?.borderColor = NSColor.systemYellow.withAlphaComponent(min(1.0, (isHovered ? 0.80 : 0.52) + contrastBoost)).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.09 : 0.045).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(min(1.0, (isHovered ? 0.18 : 0.09) + contrastBoost)).cgColor
            }
        }
    }

    private func buildContent() {
        let pad = scale.padding
        let prio = group.highestPriority

        let stripeColor: NSColor?
        switch prio {
        case .mention: stripeColor = NSColor.systemOrange
        case .dm: stripeColor = NSColor.systemBlue
        case .group, .bot: stripeColor = group.isPinned ? NSColor.systemYellow : nil
        }
        if let stripeColor {
            accentStripeView.translatesAutoresizingMaskIntoConstraints = false
            accentStripeView.wantsLayer = true
            accentStripeView.layer?.backgroundColor = stripeColor.withAlphaComponent(0.92).cgColor
            addSubview(accentStripeView)
            NSLayoutConstraint.activate([
                accentStripeView.leadingAnchor.constraint(equalTo: leadingAnchor),
                accentStripeView.topAnchor.constraint(equalTo: topAnchor),
                accentStripeView.bottomAnchor.constraint(equalTo: bottomAnchor),
                accentStripeView.widthAnchor.constraint(equalToConstant: 3.5),
            ])
        }

        var topRowViews: [NSView] = []

        if group.isPinned {
            topRowViews.append(
                makePill(
                    text: "📌 고정",
                    background: NSColor.systemYellow.withAlphaComponent(0.28),
                    textColor: NSColor.systemYellow
                )
            )
        }

        if let badgeText = prio.badgeText {
            let badgeColor: NSColor
            switch prio {
            case .mention: badgeColor = NSColor.systemOrange
            case .dm: badgeColor = NSColor.systemBlue
            case .bot: badgeColor = NSColor.white.withAlphaComponent(0.20)
            case .group: badgeColor = NSColor.systemGray
            }
            topRowViews.append(makePill(text: badgeText, background: badgeColor, textColor: .white))
        }

        let titleLabel = NSTextField(wrappingLabelWithString: group.title)
        titleLabel.font = NSFont.systemFont(ofSize: scale.titleFontSize, weight: .bold)
        titleLabel.textColor = prio == .bot ? NSColor.white.withAlphaComponent(0.84) : .white
        titleLabel.usesSingleLineMode = (scale.titleMaxLines == 1)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = scale.titleMaxLines
        titleLabel.isSelectable = false
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topRowViews.append(titleLabel)

        if group.messages.count > 1 {
            topRowViews.append(
                makePill(
                    text: "\(group.messages.count)건",
                    background: NSColor.white.withAlphaComponent(0.18),
                    textColor: NSColor.white.withAlphaComponent(0.92)
                )
            )
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topRowViews.append(spacer)

        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: scale.timeFontSize, weight: .medium)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        updateRelativeTime()
        topRowViews.append(timeLabel)

        let topRow = NSStackView(views: topRowViews)
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.setContentCompressionResistancePriority(.required, for: .vertical)

        var verticalViews: [NSView] = [topRow]

        let maxMessagesToShow: Int
        switch scale {
        case .hero, .large: maxMessagesToShow = 3
        case .medium, .compact: maxMessagesToShow = 2
        case .dense: maxMessagesToShow = 1
        }

        if group.messages.count > maxMessagesToShow {
            let hiddenCount = group.messages.count - maxMessagesToShow
            let foldedLbl = NSTextField(labelWithString: "이전 메시지 \(hiddenCount)건 더 있음")
            foldedLbl.font = NSFont.systemFont(ofSize: max(10, scale.timeFontSize - 1), weight: .medium)
            foldedLbl.textColor = NSColor.white.withAlphaComponent(0.46)
            foldedLbl.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
            verticalViews.append(foldedLbl)
        }

        let visibleMessages = Array(group.messages.prefix(maxMessagesToShow).reversed())
        for (msgIdx, msg) in visibleMessages.enumerated() {
            if msgIdx > 0 {
                let sep = NSView()
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.wantsLayer = true
                sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
                sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
                verticalViews.append(sep)
            }

            let isPrimaryMsg = (msgIdx == visibleMessages.count - 1)
            let fontSize = isPrimaryMsg ? scale.bodyFontSize : max(12, scale.bodyFontSize - 3)
            let maxLines: Int
            if visibleMessages.count == 1 {
                maxLines = scale.bodyMaxLines
            } else if isPrimaryMsg {
                maxLines = max(2, scale.bodyMaxLines - 2)
            } else {
                maxLines = 2
            }

            let hasBodyOrSender = !msg.cleanBody.isEmpty || !(msg.sender ?? "").isEmpty
            if hasBodyOrSender || msg.attachment?.hasContent != true {
                let msgLabel = NSTextField(wrappingLabelWithString: "")
                msgLabel.attributedStringValue = formatMessageAttributedString(
                    message: msg,
                    fontSize: fontSize,
                    isPrimary: isPrimaryMsg,
                    isBotCard: prio == .bot,
                    showTimeCue: visibleMessages.count > 1 && !isPrimaryMsg
                )
                msgLabel.usesSingleLineMode = false
                msgLabel.lineBreakMode = .byTruncatingTail
                msgLabel.maximumNumberOfLines = (msg.attachment?.hasContent == true) ? min(maxLines, 2) : maxLines
                msgLabel.isSelectable = false
                msgLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                verticalViews.append(msgLabel)
            }

            if let att = msg.attachment, att.hasContent {
                verticalViews.append(
                    makeAttachmentView(
                        attachment: att,
                        scale: scale,
                        isPrimary: isPrimaryMsg,
                        messageCount: visibleMessages.count
                    )
                )
            }
        }

        let mainStack = NSStackView(views: verticalViews)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = scale.stackSpacing
        self.mainStackView = mainStack
        addSubview(mainStack)
        applyVisualDecay(now: Date())

        // Bottom action strip (high-visibility PillActionButtons)
        let isCompactScale = (scale == .compact || scale == .dense)
        let btnHeight: CGFloat = isCompactScale ? 22 : 26
        let btnFontSize: CGFloat = isCompactScale ? 10.5 : 11.5
        let btnPad: CGFloat = isCompactScale ? 8 : 10
        let btnIconSize: CGFloat = isCompactScale ? 10.5 : 11.5

        copyButton = PillActionButton(
            leadingSymbol: "doc.on.doc",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: 0.14,
            hoverAlpha: 0.28,
            borderAlpha: 0.24,
            toolTip: group.messages.first?.attachment?.validLinkURL != nil ? "첨부 링크 복사" : "최신 메시지 복사",
            onTap: { [weak self] in
                self?.copyLatestPayload()
            }
        )

        snoozeButton = PillActionButton(
            leadingSymbol: "clock",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: 0.14,
            hoverAlpha: 0.28,
            borderAlpha: 0.24,
            toolTip: "나중에 다시 보기 (카드 임시 보류)",
            onTap: { [weak self] in
                self?.showSnoozeMenu()
            }
        )
        snoozeButton.isHidden = (onSnooze == nil)

        pinButton = PillActionButton(
            leadingSymbol: group.isPinned ? "pin.fill" : "pin",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: group.isPinned ? 0.28 : 0.14,
            hoverAlpha: 0.36,
            borderAlpha: group.isPinned ? 0.55 : 0.24,
            toolTip: group.isPinned ? "상단 고정 해제" : "상단에 고정 (모두 지우기·자동 정리에서 보호)",
            onTap: { [weak self] in
                self?.onTogglePin()
            }
        )

        muteButton = PillActionButton(
            title: isCompactScale ? "숨김" : "숨기기",
            leadingSymbol: "bell.slash.fill",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: btnPad,
            cornerRadius: 8,
            baseAlpha: 0.16,
            hoverAlpha: 0.28,
            borderAlpha: 0.28,
            toolTip: "이 대화방 알림 숨기기",
            onTap: { [weak self] in
                self?.onMute()
            }
        )

        closeButton = PillActionButton(
            title: isCompactScale ? nil : "닫기",
            leadingSymbol: "xmark",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 7 : btnPad,
            cornerRadius: 8,
            baseAlpha: 0.16,
            hoverAlpha: 0.28,
            borderAlpha: 0.28,
            toolTip: "두레이를 열지 않고 카드만 닫기",
            onTap: { [weak self] in
                self?.onDismiss()
            }
        )

        var actionViews: [NSView] = []
        if scale == .hero || scale == .large {
            let useDeepLink = Preferences.shared.useDeepLinkOnCardClick
            let openHint = NSTextField(labelWithString: useDeepLink ? "클릭하여 대화방 열기" : "클릭하여 메신저 열기")
            openHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            openHint.textColor = NSColor.white.withAlphaComponent(0.42)
            openHint.toolTip = useDeepLink
                ? "해당 대화방으로 이동합니다 (⌥클릭: 재로딩 없이 메신저 열기)"
                : "메신저 창을 새로고침 없이 앞으로 가져옵니다 (⌥클릭: 대화방 딥링크 이동)"
            openHint.lineBreakMode = .byTruncatingTail
            openHint.maximumNumberOfLines = 1
            openHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            actionViews.append(openHint)
        }
        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actionViews.append(actionSpacer)
        actionViews.append(copyButton)
        actionViews.append(snoozeButton)
        actionViews.append(pinButton)
        actionViews.append(muteButton)
        actionViews.append(closeButton)

        let actionRow = NSStackView(views: actionViews)
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 6
        actionRow.setContentCompressionResistancePriority(.required, for: .vertical)
        let idleAlpha: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.78 : 0.42
        actionRow.alphaValue = isHovered ? 1.0 : idleAlpha
        self.actionRowView = actionRow
        addSubview(actionRow)

        let bottomPad = max(10, pad - 6)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            mainStack.topAnchor.constraint(equalTo: topAnchor, constant: pad),
            mainStack.bottomAnchor.constraint(lessThanOrEqualTo: actionRow.topAnchor, constant: -8),
            topRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),

            actionRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            actionRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            actionRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomPad),
        ])

        for subview in verticalViews where subview !== topRow {
            subview.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }
    }

    private func makeAttachmentView(
        attachment: NotificationAttachment,
        scale: CardScale,
        isPrimary: Bool,
        messageCount: Int
    ) -> NSView {
        let container = ClickableAttachmentBox(isPrimary: isPrimary)

        let accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = NSColor.fromDoorayColor(attachment.colorHex).cgColor
        container.addSubview(accentBar)

        let titleBaseSize: CGFloat
        let textBaseSize: CGFloat
        let textMaxLinesSingle: Int
        let vPad: CGFloat
        switch scale {
        case .hero:
            titleBaseSize = 16
            textBaseSize = 15
            textMaxLinesSingle = 6
            vPad = 10
        case .large:
            titleBaseSize = 14
            textBaseSize = 13.5
            textMaxLinesSingle = 5
            vPad = 8
        case .medium:
            titleBaseSize = 12.5
            textBaseSize = 12
            textMaxLinesSingle = 3
            vPad = 7
        case .compact:
            titleBaseSize = 11.5
            textBaseSize = 11
            textMaxLinesSingle = 2
            vPad = 6
        case .dense:
            titleBaseSize = 11.5
            textBaseSize = 11
            textMaxLinesSingle = 1
            vPad = 5
        }

        let fontMultiplier = Preferences.shared.fontScale.multiplier
        let titleSize = round((isPrimary ? titleBaseSize : max(10.5, titleBaseSize - 2)) * fontMultiplier)
        let textSize = round((isPrimary ? textBaseSize : max(10.0, textBaseSize - 1.5)) * fontMultiplier)
        let textMaxLines = (messageCount == 1) ? textMaxLinesSingle : (isPrimary ? 2 : 1)

        let linkURL = attachment.validLinkURL
        let extraSuffix = attachment.extraCount > 0 ? " (+\(attachment.extraCount)개 첨부)" : ""
        let titleBaseColor = NSColor(calibratedRed: 0.49, green: 0.74, blue: 1.0, alpha: isPrimary ? 0.98 : 0.78)
        let titleFont = NSFont.systemFont(ofSize: titleSize, weight: .semibold)

        var innerViews: [NSView] = []
        if let title = attachment.title, !title.isEmpty {
            let displayTitle = (linkURL != nil ? "\(title) ↗" : title) + extraSuffix
            let titleLbl = NSTextField(wrappingLabelWithString: "")
            titleLbl.attributedStringValue = MentionHighlighter.attributedString(
                text: displayTitle,
                baseFont: titleFont,
                baseColor: titleBaseColor
            )
            titleLbl.usesSingleLineMode = (scale != .hero && scale != .large)
            titleLbl.lineBreakMode = .byTruncatingTail
            titleLbl.maximumNumberOfLines = (scale == .hero || scale == .large) ? 2 : 1
            titleLbl.isSelectable = false
            innerViews.append(titleLbl)
        } else if linkURL != nil || attachment.extraCount > 0 {
            let labelStr = (linkURL != nil ? "링크 열기 ↗" : "첨부") + extraSuffix
            let linkLbl = NSTextField(labelWithString: labelStr)
            linkLbl.font = titleFont
            linkLbl.textColor = titleBaseColor
            linkLbl.isSelectable = false
            innerViews.append(linkLbl)
        }

        if let text = attachment.text, !text.isEmpty {
            let textLbl = NSTextField(wrappingLabelWithString: "")
            textLbl.attributedStringValue = MentionHighlighter.attributedString(
                text: text,
                baseFont: NSFont.systemFont(ofSize: textSize, weight: .regular),
                baseColor: NSColor.white.withAlphaComponent(isPrimary ? 0.88 : 0.68)
            )
            textLbl.usesSingleLineMode = false
            textLbl.lineBreakMode = .byTruncatingTail
            textLbl.maximumNumberOfLines = textMaxLines
            textLbl.isSelectable = false
            textLbl.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            innerViews.append(textLbl)
        }

        let stack = NSStackView(views: innerViews)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: container.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3.5),

            stack.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: vPad),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -vPad),
        ])

        for sub in innerViews {
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        var attSummaryParts: [String] = []
        if let attTitle = attachment.title, !attTitle.isEmpty { attSummaryParts.append(attTitle) }
        if let attText = attachment.text, !attText.isEmpty { attSummaryParts.append(attText) }
        if linkURL != nil { attSummaryParts.append("링크 열기") }
        if !attSummaryParts.isEmpty {
            container.accessibilitySummary = attSummaryParts.joined(separator: ", ")
        }

        if let linkURL {
            container.toolTip = "클릭하여 브라우저에서 열기: \(linkURL.absoluteString)"
            container.onTap = { [weak self] in
                self?.onOpenAttachmentLink(linkURL)
            }
        }

        return container
    }

    private func makePill(text: String, background: NSColor, textColor: NSColor) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = background.cgColor
        container.layer?.cornerRadius = 6

        let lbl = NSTextField(labelWithString: text)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = NSFont.systemFont(ofSize: round(10 * Preferences.shared.fontScale.multiplier), weight: .bold)
        lbl.textColor = textColor
        container.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            lbl.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            lbl.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        container.setContentHuggingPriority(.required, for: .horizontal)
        container.setContentCompressionResistancePriority(.required, for: .horizontal)
        return container
    }

    private func formatMessageAttributedString(
        message: DoorayNotification,
        fontSize: CGFloat,
        isPrimary: Bool,
        isBotCard: Bool,
        showTimeCue: Bool = false
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseAlpha: CGFloat = isBotCard ? (isPrimary ? 0.78 : 0.62) : (isPrimary ? 0.94 : 0.72)
        let bodyColor = NSColor.white.withAlphaComponent(baseAlpha)

        if showTimeCue {
            let cueAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: max(10, fontSize - 2), weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.45),
            ]
            result.append(NSAttributedString(string: "\(toastTimeFormatter.string(from: message.deliveredDate))  ", attributes: cueAttr))
        }

        if let sender = message.sender, !sender.isEmpty {
            let senderColor: NSColor
            if message.priority == .mention {
                senderColor = NSColor.systemOrange.blended(withFraction: 0.35, of: .white) ?? .white
            } else {
                senderColor = NSColor(calibratedRed: 0.56, green: 0.80, blue: 1.0, alpha: isPrimary ? 0.96 : 0.78)
            }
            let senderAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: senderColor,
            ]
            let senderText = message.cleanBody.isEmpty ? sender : "\(sender)  "
            result.append(NSAttributedString(string: senderText, attributes: senderAttr))
        }

        if !message.cleanBody.isEmpty {
            result.append(
                MentionHighlighter.attributedString(
                    text: message.cleanBody,
                    baseFont: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                    baseColor: bodyColor
                )
            )
        }
        return result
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

    func syncHoverFromCursor() {
        var inside = false
        if let win = window {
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
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        let prioLabel = group.highestPriority.badgeText ?? "일반"
        let latest = group.messages.first
        let snippetRaw = latest?.attachment?.title ?? latest?.cleanBody ?? ""
        let snippet = snippetRaw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if snippet.isEmpty {
            return "\(group.title), \(prioLabel) 알림 \(group.messages.count)건"
        }
        return "\(group.title), \(prioLabel) 알림 \(group.messages.count)건, \(String(snippet.prefix(80)))"
    }
    override func accessibilityPerformPress() -> Bool {
        onActivate(false)
        return true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let copyRect = convert(copyButton.bounds, from: copyButton)
        let snoozeRect = convert(snoozeButton.bounds, from: snoozeButton)
        let pinRect = convert(pinButton.bounds, from: pinButton)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        let muteRect = convert(muteButton.bounds, from: muteButton)
        if copyRect.contains(pt)
            || (!snoozeButton.isHidden && snoozeRect.contains(pt))
            || pinRect.contains(pt)
            || closeRect.contains(pt)
            || muteRect.contains(pt) {
            return
        }
        if bounds.contains(pt) {
            onActivate(event.modifierFlags.contains(.option))
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismiss()
        }
    }
}

final class BotTickerBarView: NSView {
    private var closeButton: PillActionButton!
    private let onActivate: (NSView) -> Void
    private let onDismissAll: () -> Void
    private let accessibilitySummaryText: String
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.11 : 0.06).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.24 : 0.13).cgColor
        }
    }

    init(
        frame: NSRect,
        botGroups: [ChannelCardGroup],
        onActivate: @escaping (NSView) -> Void,
        onDismissAll: @escaping () -> Void
    ) {
        self.onActivate = onActivate
        self.onDismissAll = onDismissAll
        let totalCount = botGroups.reduce(0) { $0 + $1.messages.count }
        self.accessibilitySummaryText = "봇 및 뉴스 알림 \(botGroups.count)개 대화방, 총 \(totalCount)건"
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        toolTip = "클릭하여 봇/뉴스 알림 목록 보기 (우클릭: 모두 비우기)"

        let badgeContainer = NSView()
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        badgeContainer.layer?.cornerRadius = 6
        let fontMultiplier = Preferences.shared.fontScale.multiplier
        let botTotalMsgs = botGroups.reduce(0) { $0 + $1.messages.count }
        let badgeLabel = NSTextField(labelWithString: "BOT \(botTotalMsgs)건")
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: round(10 * fontMultiplier), weight: .bold)
        badgeLabel.textColor = NSColor.white.withAlphaComponent(0.90)
        badgeContainer.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -6),
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 2),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -2),
        ])
        badgeContainer.setContentHuggingPriority(.required, for: .horizontal)
        badgeContainer.setContentCompressionResistancePriority(.required, for: .horizontal)

        let summaryParts = botGroups.prefix(4).map { grp -> String in
            let latest = grp.messages.first
            let snippet = (latest?.cleanBody ?? "").replacingOccurrences(of: "\n", with: " ")
            let attTitle = (latest?.attachment?.title ?? "").replacingOccurrences(of: "\n", with: " ")
            if !attTitle.isEmpty && !snippet.isEmpty {
                return "[\(grp.title)] \(snippet) — \(attTitle)"
            }
            if !attTitle.isEmpty {
                return "[\(grp.title)] \(attTitle)"
            }
            if snippet.isEmpty { return "[\(grp.title)]" }
            return "[\(grp.title)] \(snippet)"
        }
        let summaryText = summaryParts.joined(separator: "   ·   ")

        let summaryLabel = NSTextField(labelWithString: summaryText)
        summaryLabel.font = NSFont.systemFont(ofSize: round(12.5 * fontMultiplier), weight: .regular)
        summaryLabel.textColor = NSColor.white.withAlphaComponent(0.76)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton = PillActionButton(
            leadingSymbol: "xmark",
            iconSize: round(10 * fontMultiplier),
            height: round(22 * fontMultiplier),
            horizontalPadding: 6,
            cornerRadius: round(11 * fontMultiplier),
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
        row.spacing = 10
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { accessibilitySummaryText }
    override func accessibilityPerformPress() -> Bool {
        onActivate(self)
        return true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        if closeRect.contains(pt) {
            return
        }
        if bounds.contains(pt) {
            onActivate(self)
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismissAll()
        }
    }
}

private final class ClickablePillView: NSView {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateHoverBorder() }
    }

    var onTap: (() -> Void)? {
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { onTap != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { onTap != nil ? .button : nil }
    override func accessibilityLabel() -> String? {
        if let lbl = subviews.compactMap({ $0 as? NSTextField }).first {
            let text = lbl.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return toolTip
    }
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

private final class HoverTrackingHeaderView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private(set) var isHovered = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncHoverFromCursor() {
        guard let win = window else {
            if isHovered {
                isHovered = false
                onHoverChanged?(false)
            }
            return
        }
        let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let localPt = convert(winPt, from: nil)
        let inside = visibleRect.contains(localPt)
        if isHovered != inside {
            isHovered = inside
            onHoverChanged?(inside)
        }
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
            onHoverChanged?(inside)
        }
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        onHoverChanged?(false)
    }

    override func viewDidHide() {
        super.viewDidHide()
        if isHovered {
            isHovered = false
            onHoverChanged?(false)
        }
    }
}

final class DedicatedBoardPanel: NSPanel, NSWindowDelegate {
    private static let headerHeight: CGFloat = 48
    private static let outerPadding: CGFloat = 16
    private static let cardGap: CGFloat = 12

    private static let koreanDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "M월 d일 (E)"
        df.locale = Locale(identifier: "ko_KR")
        return df
    }()

    private static let doorayIcon: NSImage = {
        let icon: NSImage
        if FileManager.default.fileExists(atPath: Constants.doorayAppPath) {
            icon = NSWorkspace.shared.icon(forFile: Constants.doorayAppPath)
        } else {
            icon = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Dooray") ?? NSImage()
        }
        return icon
    }()

    private var groups: [ChannelCardGroup] = []
    private var snoozedSummaries: [(id: UUID, title: String, wakeAt: Date)] = []
    private var watcherStatus: WatcherStatus = .initializing
    private var undoTitle: String?
    var dailySummaryProvider: (() -> String?)?
    private var clockTimer: Timer?
    private var cardViews: [BoardCardView] = []
    private weak var activeScrollView: NSScrollView?
    private var savedScrollY: CGFloat = 0
    private var isDisplaySleeping = false
    private var isHeaderHovered = false

    private let backdropTintView = NSView()
    private let headerView = HoverTrackingHeaderView()
    private var headerLeftStack: NSStackView!
    private var headerRightStack: NSStackView!
    private var headerTitleLabel: NSTextField!
    private let statusPill = ClickablePillView()
    private let statusPillLabel = NSTextField(labelWithString: "")
    private let watcherErrorPill = ClickablePillView()
    private let watcherErrorPillLabel = NSTextField(labelWithString: "")
    private let pausedPill = ClickablePillView()
    private let pausedPillLabel = NSTextField(labelWithString: "")
    private let snoozedPill = ClickablePillView()
    private let snoozedPillLabel = NSTextField(labelWithString: "")
    private let priorityPill = NSView()
    private let priorityPillLabel = NSTextField(labelWithString: "")
    private let filterPill = ClickablePillView()
    private let filterPillLabel = NSTextField(labelWithString: "")
    private let headerClockLabel = NSTextField(labelWithString: "")
    private var hideBoardButton: PillActionButton!
    private var displayButton: PillActionButton!
    private var displayButtonMaxWidthConstraint: NSLayoutConstraint?
    private var settingsButton: PillActionButton!
    private var undoButton: PillActionButton!
    private var clearAllButton: PillActionButton!
    private let canvasContainer = NSView()

    // Standby views (updated on clock tick when empty)
    private weak var standbyIconView: NSImageView?
    private weak var standbyClockLabel: NSTextField?
    private weak var standbyDateLabel: NSTextField?
    private weak var standbySummaryLabel: NSTextField?
    private weak var standbyCenterXConstraint: NSLayoutConstraint?
    private weak var standbyCenterYConstraint: NSLayoutConstraint?
    private weak var botTickerView: BotTickerBarView?
    private var pixelShiftStep: Int = 0
    private var lastPixelShiftMinute: Int = -1

    var onGroupActivate: ((UUID, Bool) -> Void)?
    var onGroupDismiss: ((UUID) -> Void)?
    var onGroupMute: ((String) -> Void)?
    var onGroupTogglePin: ((UUID) -> Void)?
    var onGroupSnooze: ((UUID, TimeInterval) -> Void)?
    var onWakeSnoozedGroup: ((UUID) -> Void)?
    var onWakeAllSnoozed: (() -> Void)?
    var onGroupOpenLink: ((UUID, URL) -> Void)?
    var onDismissBotGroups: (() -> Void)?
    var onHideBoard: (() -> Void)?
    var onSelectDisplay: ((String, UInt32?) -> Void)?
    var onPromptCustomDisplay: (() -> Void)?
    var onOpenSettingsMenu: ((NSView) -> Void)?
    var onOpenFullDiskAccess: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onResetFilterToAll: (() -> Void)?
    var onPauseStateTransition: (() -> Void)?
    var onUndoDismissed: (() -> Void)?
    var onClearAll: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.appearance = NSAppearance(named: .darkAqua)
        self.isFloatingPanel = true
        self.sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false
        self.delegate = self

        buildShell(size: frame.size)
        syncClockTimerState()
        refreshAll(highlightedGroupId: nil, pulseHighPriority: false)
    }

    func updateSharingType() {
        sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        syncClockTimerState()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncClockTimerState()
    }

    private func syncClockTimerState() {
        let shouldRun = !isDisplaySleeping && occlusionState.contains(.visible)
        if shouldRun {
            if clockTimer == nil {
                startClockTimer()
            } else {
                updateClocks()
            }
        } else {
            clockTimer?.invalidate()
            clockTimer = nil
        }
    }

    deinit {
        clockTimer?.invalidate()
    }

    override func close() {
        delegate = nil
        clockTimer?.invalidate()
        clockTimer = nil
        super.close()
    }

    func update(
        groups: [ChannelCardGroup],
        watcherStatus: WatcherStatus,
        highlightedGroupId: UUID?,
        pulseHighPriority: Bool,
        undoTitle: String? = nil,
        snoozedSummaries: [(id: UUID, title: String, wakeAt: Date)] = []
    ) {
        self.groups = groups
        self.watcherStatus = watcherStatus
        self.undoTitle = undoTitle
        self.snoozedSummaries = snoozedSummaries
        refreshAll(highlightedGroupId: highlightedGroupId, pulseHighPriority: pulseHighPriority)
    }

    func updateWatcherStatus(_ status: WatcherStatus) {
        self.watcherStatus = status
        updateHeaderControls()
        if groups.isEmpty {
            rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
        }
    }

    func refreshHeaderFilterPill() {
        updateHeaderControls()
    }

    func syncHeaderHoverFromCursor() {
        headerView.syncHoverFromCursor()
    }

    var headerLeftFrameForTesting: NSRect { headerLeftStack.frame }
    var headerRightFrameForTesting: NSRect { headerRightStack.frame }

    func refreshPauseState() {
        updateHeaderControls()
        if groups.isEmpty {
            rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
        } else {
            updateBackdropForCurrentState()
        }
    }

    func refreshClock() {
        updateClocks()
    }

    func refreshAppearance() {
        updateBackdropForCurrentState()
        rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
    }

    private static let pixelShiftOrbit: [(CGFloat, CGFloat)] = [
        (0, -6), (8, -10), (14, -6), (18, 0),
        (14, 6), (6, 8), (0, 6), (-8, 2),
        (-14, -4), (-18, -8), (-12, -12), (-4, -10),
    ]

    private var shouldDimStandby: Bool {
        groups.isEmpty && (
            Preferences.shared.dimStandbyMode
                || Preferences.shared.isQuietHoursActive
                || Preferences.shared.isFocusSyncPauseActive
        )
    }

    private func updateBackdropForCurrentState() {
        if shouldDimStandby {
            // True OLED black to minimize burn-in & glare on external OLEDs
            backdropTintView.layer?.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 1.0).cgColor
            standbyIconView?.alphaValue = 0.45
            standbyClockLabel?.textColor = NSColor.white.withAlphaComponent(0.42)
            standbyDateLabel?.textColor = NSColor.white.withAlphaComponent(0.30)
            let keepHeaderBright = !snoozedSummaries.isEmpty || watcherStatus.isPermissionDenied
            headerView.alphaValue = (isHeaderHovered || keepHeaderBright) ? 1.0 : 0.38
        } else {
            let alpha = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                ? 0.96
                : Preferences.shared.backdropOpacity.alpha
            backdropTintView.layer?.backgroundColor = NSColor(
                calibratedWhite: 0.06,
                alpha: alpha
            ).cgColor
            standbyIconView?.alphaValue = 1.0
            standbyClockLabel?.textColor = .white
            standbyDateLabel?.textColor = NSColor.white.withAlphaComponent(0.65)
            headerView.alphaValue = 1.0
        }
    }

    func updateBoardFrame(_ frame: NSRect) {
        guard self.frame != frame else { return }
        setFrame(frame, display: true)
        updateHeaderControls()
        rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
    }

    private func startClockTimer() {
        clockTimer?.invalidate()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.updateClocks()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
        updateClockLabelsOnly()
    }

    private func updateClockLabelsOnly(now: Date = Date()) {
        let timeStr = toastTimeFormatter.string(from: now)
        headerClockLabel.stringValue = timeStr
        standbyClockLabel?.stringValue = timeStr
        standbyDateLabel?.stringValue = DedicatedBoardPanel.koreanDateFormatter.string(from: now)
        let summary = dailySummaryProvider?()
        if let summary, !summary.isEmpty {
            standbySummaryLabel?.stringValue = summary
            standbySummaryLabel?.isHidden = false
        } else {
            standbySummaryLabel?.stringValue = ""
            standbySummaryLabel?.isHidden = true
        }
        if shouldDimStandby && !MotionPreferences.shouldReduceMotion {
            let minuteBucket = Int(now.timeIntervalSince1970 / 60.0)
            if minuteBucket != lastPixelShiftMinute {
                lastPixelShiftMinute = minuteBucket
                pixelShiftStep = (pixelShiftStep + 1) % DedicatedBoardPanel.pixelShiftOrbit.count
            }
            let offset = DedicatedBoardPanel.pixelShiftOrbit[pixelShiftStep]
            standbyCenterXConstraint?.constant = offset.0
            standbyCenterYConstraint?.constant = offset.1
        } else {
            standbyCenterXConstraint?.constant = 0
            standbyCenterYConstraint?.constant = -6
        }
        for card in cardViews {
            card.updateRelativeTime(now: now)
        }
    }

    private func updateClocks() {
        updateClockLabelsOnly()
        let wasPaused = !pausedPill.isHidden
        let isNowPaused = Preferences.shared.isEffectivelyPaused
        if wasPaused != isNowPaused || Preferences.shared.hasExpiredPauseTimer {
            onPauseStateTransition?()
        }
    }

    private func buildShell(size: NSSize) {
        let rootRect = NSRect(origin: .zero, size: size)

        let effectView = NSVisualEffectView(frame: rootRect)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active

        backdropTintView.frame = rootRect
        backdropTintView.autoresizingMask = [.width, .height]
        backdropTintView.wantsLayer = true
        backdropTintView.layer?.backgroundColor = NSColor(
            calibratedWhite: 0.06,
            alpha: Preferences.shared.backdropOpacity.alpha
        ).cgColor
        effectView.addSubview(backdropTintView)

        // Top Header Bar
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.onHoverChanged = { [weak self] inside in
            guard let self else { return }
            self.isHeaderHovered = inside
            let keepHeaderBright = !self.snoozedSummaries.isEmpty || self.watcherStatus.isPermissionDenied
            if self.shouldDimStandby && !keepHeaderBright {
                self.headerView.alphaValue = inside ? 1.0 : 0.38
            } else {
                self.headerView.alphaValue = 1.0
            }
        }
        backdropTintView.addSubview(headerView)

        let divider = NSView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        headerView.addSubview(divider)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let iconImg = (DedicatedBoardPanel.doorayIcon.copy() as? NSImage) ?? DedicatedBoardPanel.doorayIcon
        iconImg.size = NSSize(width: 24, height: 24)
        iconView.image = iconImg
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6
        iconView.layer?.masksToBounds = true

        let titleLabel = NSTextField(labelWithString: "Dooray 알림")
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        self.headerTitleLabel = titleLabel

        configureHeaderPill(statusPill, label: statusPillLabel)
        configureHeaderPill(watcherErrorPill, label: watcherErrorPillLabel)
        configureHeaderPill(pausedPill, label: pausedPillLabel)
        configureHeaderPill(snoozedPill, label: snoozedPillLabel)
        configureHeaderPill(priorityPill, label: priorityPillLabel)
        configureHeaderPill(filterPill, label: filterPillLabel)

        statusPillLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filterPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 680), for: .horizontal)
        pausedPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 700), for: .horizontal)
        priorityPillLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        snoozedPillLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        watcherErrorPillLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerLeft = NSStackView(views: [iconView, titleLabel, statusPill, watcherErrorPill, pausedPill, snoozedPill, priorityPill, filterPill])
        headerLeft.translatesAutoresizingMaskIntoConstraints = false
        headerLeft.orientation = .horizontal
        headerLeft.alignment = .centerY
        headerLeft.spacing = frame.width < 940 ? 6 : 8
        headerLeft.detachesHiddenViews = true
        headerLeft.setHuggingPriority(.required, for: .horizontal)
        self.headerLeftStack = headerLeft

        headerClockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        headerClockLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        headerClockLabel.setContentHuggingPriority(.required, for: .horizontal)
        headerClockLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        hideBoardButton = PillActionButton(
            leadingSymbol: "eye.slash",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 8,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "보드 일시 숨기기 (메뉴 막대에서 다시 보이기)",
            onTap: { [weak self] in
                self?.onHideBoard?()
            }
        )

        displayButton = PillActionButton(
            title: Preferences.shared.targetDisplayName,
            leadingSymbol: "display",
            trailingSymbol: "chevron.down",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "알림 보드를 표시할 모니터 변경",
            onTap: { [weak self] in
                self?.displayButtonTapped()
            }
        )

        settingsButton = PillActionButton(
            title: "설정",
            leadingSymbol: "gearshape.fill",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "필터 · 숨긴 대화방 · 표시 방식 설정",
            onTap: { [weak self] in
                guard let self else { return }
                self.onOpenSettingsMenu?(self.settingsButton)
            }
        )

        clearAllButton = PillActionButton(
            title: "모두 지우기",
            leadingSymbol: "trash",
            fontSize: 12,
            iconSize: 11,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "보드에 표시 중인 알림 모두 지우기",
            onTap: { [weak self] in
                self?.onClearAll?()
            }
        )

        undoButton = PillActionButton(
            leadingSymbol: "arrow.uturn.backward",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 8,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "방금 닫은 카드 되돌리기",
            onTap: { [weak self] in
                self?.onUndoDismissed?()
            }
        )
        undoButton.isHidden = true

        let maxDispW = displayButton.widthAnchor.constraint(lessThanOrEqualToConstant: frame.width < 1180 ? 140 : 210)
        self.displayButtonMaxWidthConstraint = maxDispW
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),
            maxDispW,
        ])

        let headerRight = NSStackView(views: [hideBoardButton, displayButton, settingsButton, headerClockLabel, undoButton, clearAllButton])
        headerRight.translatesAutoresizingMaskIntoConstraints = false
        headerRight.orientation = .horizontal
        headerRight.alignment = .centerY
        headerRight.spacing = frame.width < 940 ? 6 : 8
        headerRight.detachesHiddenViews = true
        headerRight.setHuggingPriority(.required, for: .horizontal)
        self.headerRightStack = headerRight

        headerView.addSubview(headerLeft)
        headerView.addSubview(headerRight)

        canvasContainer.translatesAutoresizingMaskIntoConstraints = false
        backdropTintView.addSubview(canvasContainer)

        NSLayoutConstraint.activate([
            headerView.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: backdropTintView.topAnchor),
            headerView.heightAnchor.constraint(equalToConstant: DedicatedBoardPanel.headerHeight),

            headerLeft.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 20),
            headerLeft.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            headerRight.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -20),
            headerRight.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            headerLeft.trailingAnchor.constraint(lessThanOrEqualTo: headerRight.leadingAnchor, constant: -12),

            divider.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            canvasContainer.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            canvasContainer.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            canvasContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            canvasContainer.bottomAnchor.constraint(equalTo: backdropTintView.bottomAnchor),
        ])

        self.contentView = effectView
    }

    private func configureHeaderPill(_ container: NSView, label: NSTextField) {
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -9),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
        ])
    }

    private func displayButtonTapped() {
        let menu = NSMenu()
        let activeName = Preferences.shared.targetDisplayName
        let activeScreen = ScreenResolver.resolveTargetScreen(named: activeName)
        let activeScreenId = activeScreen.flatMap { ScreenResolver.displayId(for: $0) }
        for (idx, screen) in NSScreen.screens.enumerated() {
            let w = Int(screen.frame.width)
            let h = Int(screen.frame.height)
            let mainTag = (idx == 0) ? " · 주 모니터" : ""
            let dispId = ScreenResolver.displayId(for: screen)
            let item = NSMenuItem(
                title: "\(screen.localizedName) (\(w)×\(h)\(mainTag))",
                action: #selector(boardDisplaySelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            var payload: [String: Any] = ["name": screen.localizedName]
            if let dispId { payload["id"] = dispId }
            item.representedObject = payload
            let isSelected = (activeScreenId != nil && dispId == activeScreenId)
                || (activeScreenId == nil && screen.localizedName == activeName)
            item.state = isSelected ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let customItem = NSMenuItem(
            title: "모니터 이름 직접 입력...",
            action: #selector(boardCustomDisplayTapped),
            keyEquivalent: ""
        )
        customItem.target = self
        menu.addItem(customItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: displayButton)
        displayButton.syncHoverFromCursor()
        headerView.syncHoverFromCursor()
    }

    @objc private func boardDisplaySelected(_ sender: NSMenuItem) {
        if let payload = sender.representedObject as? [String: Any],
           let name = payload["name"] as? String {
            onSelectDisplay?(name, payload["id"] as? UInt32)
        } else if let name = sender.representedObject as? String {
            onSelectDisplay?(name, nil)
        }
    }

    @objc private func boardCustomDisplayTapped() {
        onPromptCustomDisplay?()
    }

    private func refreshAll(highlightedGroupId: UUID?, pulseHighPriority: Bool) {
        updateHeaderControls()
        rebuildCanvas(highlightedGroupId: highlightedGroupId, pulseHighPriority: pulseHighPriority)
    }

    private func updateHeaderControls() {
        let isNarrowHeader = frame.width < 1180
        let isUltraNarrowHeader = frame.width < 840
        headerLeftStack?.spacing = frame.width < 940 ? 6 : 8
        headerRightStack?.spacing = frame.width < 940 ? 6 : 8
        headerTitleLabel.isHidden = frame.width < 1080
        displayButtonMaxWidthConstraint?.constant = isUltraNarrowHeader ? 96 : (isNarrowHeader ? 140 : 210)
        if frame.width < 760 {
            displayButton.setTitle(nil, toolTip: "알림 보드 모니터: \(Preferences.shared.targetDisplayName)")
        } else {
            displayButton.setTitle(Preferences.shared.targetDisplayName, toolTip: "알림 보드를 표시할 모니터 변경")
        }
        let mutedCount = Preferences.shared.mutedTitles.count
        if isNarrowHeader {
            settingsButton.setTitle(
                mutedCount > 0 ? "\(mutedCount)" : nil,
                toolTip: "필터 · 숨긴 대화방(\(mutedCount)) · 표시 방식 설정"
            )
        } else {
            settingsButton.setTitle(
                mutedCount > 0 ? "설정 · 숨김 \(mutedCount)" : "설정",
                toolTip: "필터 · 숨긴 대화방 · 표시 방식 설정"
            )
        }

        if let undoTitle, !undoTitle.isEmpty {
            undoButton.isHidden = false
            undoButton.toolTip = "↩ '\(undoTitle)' 되돌리기"
        } else {
            undoButton.isHidden = true
        }

        if watcherStatus.isPermissionDenied {
            watcherErrorPill.isHidden = false
            watcherErrorPill.onTap = { [weak self] in
                self?.onOpenFullDiskAccess?()
            }
            watcherErrorPill.toolTip = "클릭하여 전체 디스크 접근 권한 설정 열기"
            watcherErrorPill.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.28).cgColor
            watcherErrorPillLabel.textColor = NSColor.systemYellow
            watcherErrorPillLabel.stringValue = "⚠️ 권한 필요"
        } else if case .error = watcherStatus {
            watcherErrorPill.isHidden = false
            watcherErrorPill.onTap = nil
            watcherErrorPill.toolTip = "usernoted DB 감시 오류"
            watcherErrorPill.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor
            watcherErrorPillLabel.textColor = NSColor.systemRed
            watcherErrorPillLabel.stringValue = "⚠️ 감시 오류"
        } else {
            watcherErrorPill.isHidden = true
            watcherErrorPill.onTap = nil
            watcherErrorPill.toolTip = nil
        }

        if !groups.isEmpty {
            let totalMsgs = groups.reduce(0) { $0 + $1.messages.count }
            statusPill.isHidden = false
            statusPill.onTap = nil
            statusPill.toolTip = nil
            statusPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            statusPillLabel.textColor = .white
            statusPillLabel.stringValue = if isNarrowHeader {
                totalMsgs > groups.count ? "\(groups.count)개 · \(totalMsgs)건" : "대화방 \(groups.count)개"
            } else {
                totalMsgs > groups.count ? "대화방 \(groups.count)개 · \(totalMsgs)건" : "대화방 \(groups.count)개"
            }
            clearAllButton.isHidden = false
            let hasPinned = groups.contains { $0.isPinned }
            let hasUnpinned = groups.contains { !$0.isPinned }
            if hasPinned && hasUnpinned {
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "고정 제외 지우기",
                    toolTip: "고정(📌)된 카드는 유지하고 나머지 알림만 지웁니다"
                )
            } else if hasPinned {
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "고정 포함 지우기",
                    toolTip: "남아 있는 고정(📌) 카드까지 모두 지웁니다"
                )
            } else {
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "모두 지우기",
                    toolTip: "보드에 표시 중인 알림 모두 지우기"
                )
            }
        } else if watcherStatus.isPermissionDenied || !watcherErrorPill.isHidden {
            statusPill.isHidden = true
            statusPill.onTap = nil
            statusPill.toolTip = nil
            clearAllButton.isHidden = true
        } else if Preferences.shared.isEffectivelyPaused {
            statusPill.isHidden = true
            statusPill.onTap = nil
            statusPill.toolTip = nil
            clearAllButton.isHidden = true
        } else {
            statusPill.isHidden = false
            statusPill.onTap = nil
            statusPill.toolTip = nil
            statusPill.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.22).cgColor
            statusPillLabel.textColor = NSColor.systemGreen
            statusPillLabel.stringValue = "● 대기 중"
            clearAllButton.isHidden = true
        }

        if Preferences.shared.isEffectivelyPaused {
            pausedPill.isHidden = false
            pausedPill.onTap = { [weak self] in
                self?.onTogglePause?()
            }
            pausedPill.toolTip = (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
                ? "클릭하여 1시간 동안 알림 재개"
                : "클릭하여 알림 재개"
            pausedPill.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.26).cgColor
            pausedPillLabel.textColor = NSColor.systemYellow
            if isNarrowHeader {
                if Preferences.shared.isPaused {
                    pausedPillLabel.stringValue = "⏸ 정지"
                } else if let until = Preferences.shared.pausedUntil, until > Date() {
                    pausedPillLabel.stringValue = "⏸ \(toastTimeFormatter.string(from: until))"
                } else if Preferences.shared.isFocusSyncPauseActive {
                    pausedPillLabel.stringValue = "🌙 집중"
                } else if Preferences.shared.isQuietHoursActive {
                    pausedPillLabel.stringValue = "🌙 방해금지"
                } else {
                    pausedPillLabel.stringValue = "⏸ 정지"
                }
            } else {
                pausedPillLabel.stringValue = Preferences.shared.pauseStatusText ?? "⏸ 일시정지됨"
            }
        } else {
            pausedPill.isHidden = true
            pausedPill.onTap = nil
            pausedPill.toolTip = nil
        }

        let highMsgCount = groups.reduce(0) { acc, grp in
            acc + grp.messages.filter { $0.priority.isHighPriority }.count
        }
        if highMsgCount > 0 {
            let hasMention = groups.contains { $0.highestPriority == .mention }
            priorityPill.isHidden = false
            priorityPill.layer?.backgroundColor = (hasMention ? NSColor.systemOrange : NSColor.systemBlue).cgColor
            priorityPillLabel.textColor = .white
            priorityPillLabel.stringValue = isUltraNarrowHeader ? "⚡\(highMsgCount)" : "중요 \(highMsgCount)건"
        } else {
            priorityPill.isHidden = true
        }

        if Preferences.shared.filterMode == .dmAndMentionOnly {
            filterPill.isHidden = false
            filterPill.onTap = { [weak self] in
                self?.onResetFilterToAll?()
            }
            filterPill.toolTip = "클릭하여 전체 알림 보기로 전환"
            filterPill.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.45).cgColor
            filterPillLabel.textColor = .white
            filterPillLabel.stringValue = isNarrowHeader ? "DM·멘션" : "DM·멘션 집중"
        } else {
            filterPill.isHidden = true
            filterPill.onTap = nil
            filterPill.toolTip = nil
        }

        if !snoozedSummaries.isEmpty {
            snoozedPill.isHidden = false
            snoozedPill.onTap = { [weak self] in
                self?.showSnoozedMenu()
            }
            snoozedPill.toolTip = "임시 보류 중인 대화방 확인 및 즉시 다시 보기"
            snoozedPill.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(0.32).cgColor
            snoozedPillLabel.textColor = .white
            snoozedPillLabel.stringValue = isUltraNarrowHeader ? "⏰ \(snoozedSummaries.count)" : "⏰ 보류 \(snoozedSummaries.count)건"
        } else {
            snoozedPill.isHidden = true
            snoozedPill.onTap = nil
            snoozedPill.toolTip = nil
        }

        updateClockLabelsOnly()
    }

    private func showSnoozedMenu() {
        let menu = NSMenu()
        for entry in snoozedSummaries {
            let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt)
            let item = NSMenuItem(
                title: "⏰ \(entry.title) (\(timeStr) 복귀 · 지금 보기)",
                action: #selector(wakeSnoozedMenuItemTapped(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = entry.id.uuidString
            menu.addItem(item)
        }
        if snoozedSummaries.count > 1 {
            menu.addItem(.separator())
            let allItem = NSMenuItem(
                title: "보류 중인 카드 모두 지금 다시 보기",
                action: #selector(wakeAllSnoozedMenuItemTapped),
                keyEquivalent: ""
            )
            allItem.target = self
            menu.addItem(allItem)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: snoozedPill)
        snoozedPill.syncHoverFromCursor()
        headerView.syncHoverFromCursor()
    }

    @objc private func wakeSnoozedMenuItemTapped(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onWakeSnoozedGroup?(id)
    }

    @objc private func wakeAllSnoozedMenuItemTapped() {
        onWakeAllSnoozed?()
    }

    private func rebuildCanvas(highlightedGroupId: UUID?, pulseHighPriority: Bool) {
        if let sv = activeScrollView {
            savedScrollY = sv.contentView.bounds.origin.y
        }
        activeScrollView = nil
        for sub in canvasContainer.subviews {
            sub.removeFromSuperview()
        }
        cardViews.removeAll()
        botTickerView = nil
        standbyIconView = nil
        standbyClockLabel = nil
        standbyDateLabel = nil
        standbySummaryLabel = nil
        standbyCenterXConstraint = nil
        standbyCenterYConstraint = nil

        let totalSize = frame.size
        let pad = DedicatedBoardPanel.outerPadding
        let gap = DedicatedBoardPanel.cardGap
        let canvasW = max(200, totalSize.width - pad * 2)
        let canvasH = max(160, totalSize.height - DedicatedBoardPanel.headerHeight - pad * 2)

        if groups.isEmpty {
            savedScrollY = 0
            buildStandbyView(in: canvasContainer)
            updateBackdropForCurrentState()
            return
        }
        updateBackdropForCurrentState()

        let mainGroups = groups.filter { $0.isPinned || $0.highestPriority != .bot }
        let botGroups = groups.filter { !$0.isPinned && $0.highestPriority == .bot }

        let displayGroups: [ChannelCardGroup]
        let upperCanvasY: CGFloat
        let upperCanvasH: CGFloat

        if !mainGroups.isEmpty && !botGroups.isEmpty {
            let tickerH: CGFloat = ceil(38 * Preferences.shared.fontScale.multiplier)
            let tickerGap: CGFloat = 10
            let tickerFrame = NSRect(x: pad, y: pad, width: canvasW, height: tickerH)
            let ticker = BotTickerBarView(
                frame: tickerFrame,
                botGroups: botGroups,
                onActivate: { [weak self] anchor in
                    self?.showBotTickerMenu(from: anchor, botGroups: botGroups)
                },
                onDismissAll: { [weak self] in
                    self?.onDismissBotGroups?()
                }
            )
            botTickerView = ticker
            canvasContainer.addSubview(ticker)

            displayGroups = mainGroups
            upperCanvasY = pad + tickerH + tickerGap
            upperCanvasH = max(140, canvasH - tickerH - tickerGap)
        } else {
            displayGroups = groups
            upperCanvasY = pad
            upperCanvasH = canvasH
        }

        let count = displayGroups.count
        if count >= 7 {
            buildScrollableGrid(
                displayGroups: displayGroups,
                canvasX: pad,
                canvasY: upperCanvasY,
                canvasW: canvasW,
                canvasH: upperCanvasH,
                gap: gap,
                highlightedGroupId: highlightedGroupId,
                pulseHighPriority: pulseHighPriority
            )
            return
        }
        savedScrollY = 0

        let flippedCanvas = FlippedView(frame: NSRect(x: pad, y: upperCanvasY, width: canvasW, height: upperCanvasH))
        canvasContainer.addSubview(flippedCanvas)

        let specs = computeCardSpecs(count: count, width: canvasW, height: upperCanvasH, gap: gap)
        for (idx, grp) in displayGroups.enumerated() where idx < specs.count {
            let (rect, scale) = specs[idx]
            let isTarget = (highlightedGroupId == grp.id)
            let card = makeCardView(frame: rect, group: grp, isHighlighted: isTarget || idx == 0, scale: scale)
            flippedCanvas.addSubview(card)
            cardViews.append(card)
            if isTarget {
                animateCardEntrance(card)
                if pulseHighPriority {
                    card.triggerBorderPulse()
                }
            }
        }
    }

    private func buildStandbyView(in container: NSView) {
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let iconImg = (DedicatedBoardPanel.doorayIcon.copy() as? NSImage) ?? DedicatedBoardPanel.doorayIcon
        iconImg.size = NSSize(width: 52, height: 52)
        iconView.image = iconImg
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 12
        iconView.layer?.masksToBounds = true
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 52),
            iconView.heightAnchor.constraint(equalToConstant: 52),
        ])

        let now = Date()
        let bigClock = NSTextField(labelWithString: toastTimeFormatter.string(from: now))
        bigClock.font = NSFont.monospacedDigitSystemFont(ofSize: 56, weight: .light)
        bigClock.textColor = .white

        let dateLbl = NSTextField(labelWithString: DedicatedBoardPanel.koreanDateFormatter.string(from: now))
        dateLbl.font = NSFont.systemFont(ofSize: 18, weight: .regular)
        dateLbl.textColor = NSColor.white.withAlphaComponent(0.65)

        let statusMsg: String
        let statusColor: NSColor
        if watcherStatus.isPermissionDenied {
            statusMsg = "전체 디스크 접근 권한을 허용해 주세요"
            statusColor = NSColor.systemYellow
        } else if case .error(let msg) = watcherStatus {
            statusMsg = "알림 감시 오류: \(msg)"
            statusColor = NSColor.systemRed
        } else if Preferences.shared.isEffectivelyPaused {
            if Preferences.shared.isPaused {
                statusMsg = "알림이 일시정지되었습니다"
            } else if let until = Preferences.shared.pausedUntil, until > Date() {
                statusMsg = "\(toastTimeFormatter.string(from: until))까지 알림이 일시정지되었습니다"
            } else if Preferences.shared.isFocusSyncPauseActive {
                statusMsg = "macOS 집중 모드가 활성화되어 알림이 일시정지되었습니다"
            } else if Preferences.shared.isQuietHoursActive {
                statusMsg = "방해 금지 시간 중입니다 (\(Preferences.shared.quietHoursOption.displayTitle))"
            } else {
                statusMsg = "알림이 일시정지되었습니다"
            }
            statusColor = NSColor.systemYellow
        } else if watcherStatus == .appNotFound {
            statusMsg = "두레이 앱 알림 기록 대기 중"
            statusColor = NSColor.white.withAlphaComponent(0.55)
        } else if !snoozedSummaries.isEmpty, let earliest = snoozedSummaries.map({ $0.wakeAt }).min() {
            let wakeText = ContextualSnoozeHelper.formatWakeTime(earliest, relativeTo: now)
            statusMsg = "임시 보류 중인 알림 \(snoozedSummaries.count)건 (\(wakeText) 복귀)"
            statusColor = NSColor.systemIndigo.blended(withFraction: 0.45, of: .white) ?? .white
        } else if Preferences.shared.filterMode == .dmAndMentionOnly {
            statusMsg = "1:1 DM · @멘션 알림 대기 중"
            statusColor = NSColor.white.withAlphaComponent(0.55)
        } else {
            statusMsg = "새로운 두레이 알림 대기 중"
            statusColor = NSColor.white.withAlphaComponent(0.50)
        }

        let subtitleLbl = NSTextField(labelWithString: statusMsg)
        subtitleLbl.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        subtitleLbl.textColor = statusColor

        let currentSummary = dailySummaryProvider?() ?? ""
        let summaryLbl = NSTextField(labelWithString: currentSummary)
        summaryLbl.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        summaryLbl.textColor = NSColor.white.withAlphaComponent(0.36)
        summaryLbl.isHidden = currentSummary.isEmpty

        var stackViews: [NSView] = [iconView, bigClock, dateLbl, subtitleLbl, summaryLbl]
        if watcherStatus.isPermissionDenied {
            let fdaButton = PillActionButton(
                title: "전체 디스크 접근 권한 설정 열기",
                leadingSymbol: "lock.shield.fill",
                fontSize: 13,
                iconSize: 13,
                height: 34,
                horizontalPadding: 14,
                cornerRadius: 10,
                baseAlpha: 0.22,
                hoverAlpha: 0.34,
                borderAlpha: 0.42,
                toolTip: "시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한 열기",
                onTap: { [weak self] in
                    self?.onOpenFullDiskAccess?()
                }
            )
            stackViews.append(fdaButton)
        } else if Preferences.shared.isEffectivelyPaused {
            let resumeButton = PillActionButton(
                title: (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
                    ? "1시간 알림 재개"
                    : "알림 재개",
                leadingSymbol: "play.fill",
                fontSize: 13,
                iconSize: 12,
                height: 32,
                horizontalPadding: 14,
                cornerRadius: 10,
                baseAlpha: 0.20,
                hoverAlpha: 0.32,
                borderAlpha: 0.38,
                toolTip: "일시정지 해제 및 알림 감시 재개",
                onTap: { [weak self] in
                    self?.onTogglePause?()
                }
            )
            stackViews.append(resumeButton)
        } else if !snoozedSummaries.isEmpty {
            let wakeAllButton = PillActionButton(
                title: "보류 알림 모두 지금 보기",
                leadingSymbol: "clock.arrow.circlepath",
                fontSize: 13,
                iconSize: 12,
                height: 32,
                horizontalPadding: 14,
                cornerRadius: 10,
                baseAlpha: 0.20,
                hoverAlpha: 0.32,
                borderAlpha: 0.38,
                toolTip: "임시 보류된 대화방 카드를 보드에 즉시 복귀시킵니다",
                onTap: { [weak self] in
                    self?.onWakeAllSnoozed?()
                }
            )
            stackViews.append(wakeAllButton)
        }

        let stack = NSStackView(views: stackViews)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.detachesHiddenViews = true
        stack.spacing = 8
        stack.setCustomSpacing(12, after: iconView)
        stack.setCustomSpacing(16, after: dateLbl)
        if watcherStatus.isPermissionDenied || Preferences.shared.isEffectivelyPaused || !snoozedSummaries.isEmpty {
            stack.setCustomSpacing(14, after: summaryLbl)
        }

        container.addSubview(stack)
        let initialOffset: (CGFloat, CGFloat) = (shouldDimStandby && !MotionPreferences.shouldReduceMotion)
            ? DedicatedBoardPanel.pixelShiftOrbit[pixelShiftStep % DedicatedBoardPanel.pixelShiftOrbit.count]
            : (0, -6)
        let centerX = stack.centerXAnchor.constraint(equalTo: container.centerXAnchor, constant: initialOffset.0)
        let centerY = stack.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: initialOffset.1)
        NSLayoutConstraint.activate([centerX, centerY])

        self.standbyIconView = iconView
        self.standbyClockLabel = bigClock
        self.standbyDateLabel = dateLbl
        self.standbySummaryLabel = summaryLbl
        self.standbyCenterXConstraint = centerX
        self.standbyCenterYConstraint = centerY
    }

    private func buildScrollableGrid(
        displayGroups: [ChannelCardGroup],
        canvasX: CGFloat,
        canvasY: CGFloat,
        canvasW: CGFloat,
        canvasH: CGFloat,
        gap: CGFloat,
        highlightedGroupId: UUID?,
        pulseHighPriority: Bool
    ) {
        let scrollView = NSScrollView(frame: NSRect(x: canvasX, y: canvasY, width: canvasW, height: canvasH))
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let cols = canvasW < 840 ? 2 : 3
        let cardW = floor((canvasW - gap * CGFloat(cols - 1)) / CGFloat(cols))
        let cardH: CGFloat = ceil(186 * Preferences.shared.fontScale.multiplier)
        let rows = Int(ceil(Double(displayGroups.count) / Double(cols)))
        let docH = max(canvasH, CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * gap)

        let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: canvasW, height: docH))
        var highlightedRect: NSRect?
        for (idx, grp) in displayGroups.enumerated() {
            let row = idx / cols
            let col = idx % cols
            let x = CGFloat(col) * (cardW + gap)
            let y = CGFloat(row) * (cardH + gap)
            let rect = NSRect(x: x, y: y, width: cardW, height: cardH)
            let isTarget = (highlightedGroupId == grp.id)
            if isTarget {
                highlightedRect = rect
            }
            let card = makeCardView(frame: rect, group: grp, isHighlighted: isTarget || idx == 0, scale: .dense)
            docView.addSubview(card)
            cardViews.append(card)
            if isTarget {
                animateCardEntrance(card)
                if pulseHighPriority {
                    card.triggerBorderPulse()
                }
            }
        }

        scrollView.documentView = docView
        canvasContainer.addSubview(scrollView)
        activeScrollView = scrollView
        let maxScrollY = max(0, docH - canvasH)
        let clampedY = max(0, min(savedScrollY, maxScrollY))
        var targetY = clampedY
        if let highlightedRect {
            if highlightedRect.minY < clampedY {
                targetY = max(0, highlightedRect.minY)
            } else if highlightedRect.maxY > clampedY + canvasH {
                targetY = min(maxScrollY, highlightedRect.maxY - canvasH)
            }
        }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func buildBotTickerMenu(for botGroups: [ChannelCardGroup]) -> NSMenu {
        let menu = NSMenu()
        for grp in botGroups {
            let latest = grp.messages.first
            let rawSnippet = (latest?.attachment?.title ?? latest?.cleanBody ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = rawSnippet.isEmpty ? "" : " — \(String(rawSnippet.prefix(34)))"
            let itemTitle = "[\(grp.title)] (\(grp.messages.count)건)\(snippet)"

            let item = NSMenuItem(title: itemTitle, action: #selector(botTickerOpenGroup(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = grp.id.uuidString
            item.toolTip = Preferences.shared.useDeepLinkOnCardClick
                ? "클릭하여 해당 대화방 열기 (⌥클릭: 재로딩 없이 메신저 열기)"
                : "클릭하여 Dooray 메신저 열기 (⌥클릭: 대화방 딥링크 이동)"
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let manageRoot = NSMenuItem(title: "개별 관리 (고정 · 링크 · 숨기기 · 닫기)", action: nil, keyEquivalent: "")
        let manageSub = NSMenu()
        for grp in botGroups {
            let subRoot = NSMenuItem(title: "[\(grp.title)] (\(grp.messages.count)건)", action: nil, keyEquivalent: "")
            let sub = NSMenu()

            let pinSub = NSMenuItem(title: "📌 상단 고정", action: #selector(botTickerPinGroup(_:)), keyEquivalent: "")
            pinSub.target = self
            pinSub.representedObject = grp.id.uuidString
            sub.addItem(pinSub)

            if let url = grp.messages.compactMap({ $0.attachment?.validLinkURL }).first {
                let linkSub = NSMenuItem(title: "🔗 첨부 링크 열기", action: #selector(botTickerOpenAttachmentLink(_:)), keyEquivalent: "")
                linkSub.target = self
                linkSub.representedObject = ["id": grp.id.uuidString, "url": url]
                sub.addItem(linkSub)
            }

            let muteSub = NSMenuItem(title: "🔕 이 대화방 숨기기", action: #selector(botTickerMuteGroup(_:)), keyEquivalent: "")
            muteSub.target = self
            muteSub.representedObject = grp.title
            sub.addItem(muteSub)

            let dismissSub = NSMenuItem(title: "✕ 이 알림 닫기", action: #selector(botTickerDismissGroup(_:)), keyEquivalent: "")
            dismissSub.target = self
            dismissSub.representedObject = grp.id.uuidString
            sub.addItem(dismissSub)

            subRoot.submenu = sub
            manageSub.addItem(subRoot)
        }
        manageRoot.submenu = manageSub
        menu.addItem(manageRoot)

        let clearAll = NSMenuItem(title: "✕ 봇/뉴스 알림 모두 비우기", action: #selector(botTickerDismissAll), keyEquivalent: "")
        clearAll.target = self
        menu.addItem(clearAll)
        return menu
    }

    private func showBotTickerMenu(from anchor: NSView, botGroups: [ChannelCardGroup]) {
        let menu = buildBotTickerMenu(for: botGroups)
        let desiredY = anchor.bounds.height + 6 + menu.size.height
        let maxY = max(anchor.bounds.height + 6, frame.height - DedicatedBoardPanel.headerHeight - 24)
        menu.popUp(positioning: nil, at: NSPoint(x: 12, y: min(desiredY, maxY)), in: anchor)
        botTickerView?.syncHoverFromCursor()
    }

    @objc private func botTickerOpenGroup(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        onGroupActivate?(id, optionPressed)
    }

    @objc private func botTickerPinGroup(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onGroupTogglePin?(id)
    }

    @objc private func botTickerOpenAttachmentLink(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let str = info["id"] as? String,
              let id = UUID(uuidString: str),
              let url = info["url"] as? URL else { return }
        onGroupOpenLink?(id, url)
    }

    @objc private func botTickerMuteGroup(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        onGroupMute?(title)
    }

    @objc private func botTickerDismissGroup(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onGroupDismiss?(id)
    }

    @objc private func botTickerDismissAll() {
        onDismissBotGroups?()
    }

    private func computeCardSpecs(count: Int, width: CGFloat, height: CGFloat, gap: CGFloat) -> [(NSRect, CardScale)] {
        let halfW = floor((width - gap) / 2.0)
        let rightHalfW = width - gap - halfW
        let halfH = floor((height - gap) / 2.0)
        let bottomHalfH = height - gap - halfH
        let thirdW = floor((width - gap * 2.0) / 3.0)
        let isPortrait = height > width * 1.15

        if isPortrait {
            switch count {
            case 1:
                return [(NSRect(x: 0, y: 0, width: width, height: height), .hero)]
            case 2:
                return [
                    (NSRect(x: 0, y: 0, width: width, height: halfH), .large),
                    (NSRect(x: 0, y: halfH + gap, width: width, height: bottomHalfH), .large),
                ]
            case 3:
                if width < 700 {
                    let h1 = floor((height - gap * 2.0) * 0.40)
                    let rem = height - gap * 2.0 - h1
                    let h2 = floor(rem / 2.0)
                    let h3 = rem - h2
                    return [
                        (NSRect(x: 0, y: 0, width: width, height: h1), .large),
                        (NSRect(x: 0, y: h1 + gap, width: width, height: h2), .medium),
                        (NSRect(x: 0, y: h1 + gap + h2 + gap, width: width, height: h3), .medium),
                    ]
                } else {
                    let topH = floor((height - gap) * 0.44)
                    let botH = height - gap - topH
                    return [
                        (NSRect(x: 0, y: 0, width: width, height: topH), .large),
                        (NSRect(x: 0, y: topH + gap, width: halfW, height: botH), .medium),
                        (NSRect(x: halfW + gap, y: topH + gap, width: rightHalfW, height: botH), .medium),
                    ]
                }
            case 4:
                if width < 700 {
                    let rowH = floor((height - gap * 3.0) / 4.0)
                    let lastH = height - (rowH * 3.0 + gap * 3.0)
                    return [
                        (NSRect(x: 0, y: 0, width: width, height: rowH), .compact),
                        (NSRect(x: 0, y: rowH + gap, width: width, height: rowH), .compact),
                        (NSRect(x: 0, y: (rowH + gap) * 2.0, width: width, height: rowH), .compact),
                        (NSRect(x: 0, y: (rowH + gap) * 3.0, width: width, height: lastH), .compact),
                    ]
                } else {
                    return [
                        (NSRect(x: 0, y: 0, width: halfW, height: halfH), .medium),
                        (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: halfH), .medium),
                        (NSRect(x: 0, y: halfH + gap, width: halfW, height: bottomHalfH), .medium),
                        (NSRect(x: halfW + gap, y: halfH + gap, width: rightHalfW, height: bottomHalfH), .medium),
                    ]
                }
            case 5:
                let rowH = floor((height - gap * 2.0) / 3.0)
                let lastH = height - (rowH * 2.0 + gap * 2.0)
                return [
                    (NSRect(x: 0, y: 0, width: width, height: rowH), .medium),
                    (NSRect(x: 0, y: rowH + gap, width: halfW, height: rowH), .compact),
                    (NSRect(x: halfW + gap, y: rowH + gap, width: rightHalfW, height: rowH), .compact),
                    (NSRect(x: 0, y: (rowH + gap) * 2.0, width: halfW, height: lastH), .compact),
                    (NSRect(x: halfW + gap, y: (rowH + gap) * 2.0, width: rightHalfW, height: lastH), .compact),
                ]
            case 6:
                let rowH = floor((height - gap * 2.0) / 3.0)
                let lastH = height - (rowH * 2.0 + gap * 2.0)
                return [
                    (NSRect(x: 0, y: 0, width: halfW, height: rowH), .compact),
                    (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: rowH), .compact),
                    (NSRect(x: 0, y: rowH + gap, width: halfW, height: rowH), .compact),
                    (NSRect(x: halfW + gap, y: rowH + gap, width: rightHalfW, height: rowH), .compact),
                    (NSRect(x: 0, y: (rowH + gap) * 2.0, width: halfW, height: lastH), .compact),
                    (NSRect(x: halfW + gap, y: (rowH + gap) * 2.0, width: rightHalfW, height: lastH), .compact),
                ]
            default:
                return []
            }
        }

        switch count {
        case 1:
            return [(NSRect(x: 0, y: 0, width: width, height: height), .hero)]
        case 2:
            return [
                (NSRect(x: 0, y: 0, width: halfW, height: height), .large),
                (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: height), .large),
            ]
        case 3:
            let leftW = floor((width - gap) * 0.524)
            let rightW = width - gap - leftW
            return [
                (NSRect(x: 0, y: 0, width: leftW, height: height), .large),
                (NSRect(x: leftW + gap, y: 0, width: rightW, height: halfH), .medium),
                (NSRect(x: leftW + gap, y: halfH + gap, width: rightW, height: bottomHalfH), .medium),
            ]
        case 4:
            return [
                (NSRect(x: 0, y: 0, width: halfW, height: halfH), .medium),
                (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: halfH), .medium),
                (NSRect(x: 0, y: halfH + gap, width: halfW, height: bottomHalfH), .medium),
                (NSRect(x: halfW + gap, y: halfH + gap, width: rightHalfW, height: bottomHalfH), .medium),
            ]
        case 5:
            let thirdW3 = width - (thirdW * 2.0 + gap * 2.0)
            return [
                (NSRect(x: 0, y: 0, width: halfW, height: halfH), .medium),
                (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: halfH), .medium),
                (NSRect(x: 0, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: thirdW + gap, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: (thirdW + gap) * 2.0, y: halfH + gap, width: thirdW3, height: bottomHalfH), .compact),
            ]
        case 6:
            let thirdW3 = width - (thirdW * 2.0 + gap * 2.0)
            return [
                (NSRect(x: 0, y: 0, width: thirdW, height: halfH), .compact),
                (NSRect(x: thirdW + gap, y: 0, width: thirdW, height: halfH), .compact),
                (NSRect(x: (thirdW + gap) * 2.0, y: 0, width: thirdW3, height: halfH), .compact),
                (NSRect(x: 0, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: thirdW + gap, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: (thirdW + gap) * 2.0, y: halfH + gap, width: thirdW3, height: bottomHalfH), .compact),
            ]
        default:
            return []
        }
    }

    private func makeCardView(frame: NSRect, group: ChannelCardGroup, isHighlighted: Bool, scale: CardScale) -> BoardCardView {
        let groupId = group.id
        let roomTitle = group.title
        return BoardCardView(
            frame: frame,
            group: group,
            isHighlighted: isHighlighted,
            scale: scale,
            onActivate: { [weak self] optionPressed in
                self?.onGroupActivate?(groupId, optionPressed)
            },
            onDismiss: { [weak self] in
                self?.onGroupDismiss?(groupId)
            },
            onMute: { [weak self] in
                self?.onGroupMute?(roomTitle)
            },
            onTogglePin: { [weak self] in
                self?.onGroupTogglePin?(groupId)
            },
            onSnooze: { [weak self] duration in
                self?.onGroupSnooze?(groupId, duration)
            },
            onOpenAttachmentLink: { [weak self] url in
                self?.onGroupOpenLink?(groupId, url)
            }
        )
    }

    private func animateCardEntrance(_ card: NSView) {
        if MotionPreferences.shouldReduceMotion {
            card.alphaValue = 1.0
            return
        }
        card.alphaValue = 0.25
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            card.animator().alphaValue = 1.0
        }
    }
}

