import AppKit
import DoorayBoardCore
import Foundation

/// A menu or VoiceOver action captures the displayed ID and must resolve it again when invoked.
struct RoomRuleSelection {
    let target: RoomRuleTarget

    static func target(for item: DoorayNotification) -> RoomRuleTarget? {
        item.roomRuleKey.flatMap(RoomRuleTarget.init(key:))
    }

    static func muteTitle(isThread: Bool, temporarily: Bool = false) -> String {
        let subject = isThread ? "이 글타래" : "이 대화방"
        let action = temporarily ? "일시 알림 끄기" : "숨기기"
        return "\(subject) \(action)"
    }

    init?(for item: DoorayNotification, using resolve: (DoorayNotification) -> RoomRuleTarget?) {
        guard let target = resolve(item) else { return nil }
        self.target = target
    }

    func validatedTarget(
        for current: DoorayNotification?, using resolve: (DoorayNotification) -> RoomRuleTarget?
    ) -> RoomRuleTarget? {
        guard let current, resolve(current) == target else { return nil }
        return target
    }
}

@MainActor
public final class BoardCardView: AccessibleCardContainerView {
    private var card: ChannelCard
    private var isHighlighted: Bool
    private var scale: CardScale
    private var isDense: Bool
    private var isExpanded: Bool
    private var fontMultiplier: Double
    private var useDeepLinkOnCardClick: Bool
    var cardRoomOpening: (() -> CardRoomOpening)? {
        didSet { refreshOpenActionHint() }
    }

    private var roomOpening: CardRoomOpening {
        cardRoomOpening?() ?? CardRoomOpening(click: useDeepLinkOnCardClick, optionClick: !useDeepLinkOnCardClick)
    }

    private var roomOpenTitle: String { card.isThread ? "글타래 열기" : "대화방 열기" }

    private func openActionTitle(for opening: CardRoomOpening) -> String {
        opening.click ? roomOpenTitle : "Dooray 메신저 열기"
    }
    private var privacyModeEnabled: Bool
    var isCopyPresentationActive: (() -> Bool)?
    private weak var trackingContextMenu: NSMenu?

    private var canCopyContent: Bool {
        !privacyModeEnabled && (isCopyPresentationActive?() ?? true)
    }
    private var mentionRule: MentionRule
    private var mentionBuilder: MentionAttributedTextBuilder
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let snoozeOptionsProvider: @MainActor () -> [(title: String, wakeAt: Date)]
    private let nowProvider: () -> Date
    private let calendar: Calendar

    private let onActivate: (Bool) -> Void
    private let onDismiss: () -> Void
    var resolveRoomRuleTarget: (DoorayNotification) -> RoomRuleTarget? = RoomRuleSelection.target {
        didSet { muteButton?.isEnabled = roomRuleSelection != nil }
    }
    var currentRoomRuleItem: (() -> DoorayNotification?)?
    var roomRuleSettings: () -> SettingsSnapshot = { SettingsSnapshot() }

    private var roomRuleItem: DoorayNotification? {
        if let currentRoomRuleItem { return currentRoomRuleItem() }
        return card.messages.first
    }

    private var roomRuleSelection: RoomRuleSelection? {
        card.messages.first.flatMap { RoomRuleSelection(for: $0, using: resolveRoomRuleTarget) }
    }

    private let onMute: (RoomRuleTarget) -> Void
    private let onMuteTemporarily: ((RoomRuleTarget, TimeInterval) -> Void)?
    private let onTogglePin: () -> Void
    private let onToggleVIP: ((RoomRuleTarget) -> Void)?
    private let onSnooze: ((SnoozeSchedule) -> Void)?
    private let onOpenAttachmentLink: (URL) -> Void
    private var onToggleExpand: (() -> Void)?

    private var trackingArea: NSTrackingArea?
    private var copyButton: PillActionButton!
    private var snoozeButton: PillActionButton!
    private var pinButton: PillActionButton!
    private var closeButton: PillActionButton!
    private var muteButton: PillActionButton!
    private var expandButton: PillActionButton?
    private weak var expandedScrollViewRef: NSScrollView?
    private var pinBadgeLabelView: NSTextField?
    private var threadBadgeView: NSView?
    private var titleLabelView: NSTextField?
    private var threadTopicLabel: NSTextField?
    private var threadTopicRow: NSView?
    private var secondaryLabelAlphaValue: CGFloat = 0.64
    private let copyFeedbackWorkItem = WorkItemBox()
    private var mainStackView: NSStackView?
    private var topRowView: NSStackView?
    /// Badges on their own line above `title · time`; chosen when one line cannot hold every badge plus a readable title.
    private var isTopRowStacked = false
    private var topRowSingleLineWidth: CGFloat = 0
    private var badgeRowView: NSStackView?
    private var pinBadgeView: NSView?
    private var vipBadgeView: NSView?
    private var actionRowView: NSStackView?
    private weak var openHintLabel: NSTextField?
    private var summaryBadgeLabel: NSTextField?
    private var summaryBadgePill: NSView?
    private var summaryActionTagPill: NSView?
    private var summaryActionTagLabel: NSTextField?
    private var summaryLabel: NSTextField?
    private var summaryStripContainer: NSView?
    private var swipeUnderlayView: NSView?
    private var cardForegroundView: NSView?
    private var swipeDismissLabel: NSTextField?
    private var swipeSnoozeLabel: NSTextField?
    private var clickableAttachmentBoxes: [ClickableAttachmentBox] = []
    private var accentStripeView: NSView?
    private struct SwipeGesture {
        var delta = NSPoint.zero
        var isHorizontal: Bool?
        var thresholdHapticFired = false
    }

    private var swipeGesture: SwipeGesture?
    private var swipeVisualGeneration: UInt64 = 0
    private var bodyPress: (origin: NSPoint, opening: CardRoomOpening)?
    private var currentDecayAlpha: CGFloat = 1.0
    private var lastIncreaseContrast = false
    private var lastReduceTransparency = false
    private var lastDifferentiateWithoutColor = false
    private struct CachedMessagePreview {
        let data: Data
        let image: NSImage?
    }
    private var messagePreviewCache: [UUID: CachedMessagePreview] = [:]
    private var mediaViews: [BoardMediaPreviewView] = []
    private var animationsPaused: Bool

    private struct MessageTextCacheKey: Hashable {
        let messageId: UUID
        let deliveredDate: Date
        let fontSizeKey: Int
        let isPrimary: Bool
        let isBotCard: Bool
        let showTimeCue: Bool
        let priority: PriorityTier
        let sender: String
        let displayBody: String
        let revision: MessageRevision?
        let forwardedFrom: String?
        let isSingleLine: Bool
        let highContrast: Bool
        let timeZoneIdentifier: String
    }
    private var formattedMessageCache: [MessageTextCacheKey: NSAttributedString] = [:]
    private struct MessageField {
        let label: NSTextField
        let id: UUID
        let timeCue: Date?
    }
    private var messageFields: [MessageField] = []
    private weak var countLabel: NSTextField?
    public private(set) var contentRebuildCountForTesting: Int = 0
    public let timeLabel = NSTextField(labelWithString: "")

    public var actionButtonsForTesting: [PillActionButton] {
        [copyButton, snoozeButton, pinButton, muteButton, closeButton].compactMap { $0 }
    }
    public var summaryBadgeTextForTesting: String? { summaryBadgeLabel?.stringValue }
    public var summaryLabelTextForTesting: String? { summaryLabel?.stringValue }
    public var summaryActionTagTextForTesting: String? {
        guard let pill = summaryActionTagPill, !pill.isHidden else { return nil }
        return summaryActionTagLabel?.stringValue
    }
    public var summaryLabelMaxLinesForTesting: Int? { summaryLabel?.maximumNumberOfLines }
    public var isPinBadgeVisibleForTesting: Bool { pinBadgeView?.isHidden == false }
    public var pinBadgeTextForTesting: String? { pinBadgeLabelView?.stringValue }
    public var isThreadBadgeVisibleForTesting: Bool { threadBadgeView?.isHidden == false }
    public var displayedTitleTextForTesting: String? { titleLabelView?.stringValue }
    public var isTopRowStackedForTesting: Bool { isTopRowStacked }
    /// Empty when every visible label, pill and button sits fully inside the card and content stays above the action row.
    public var layoutIssuesForTesting: [String] {
        layoutSubtreeIfNeeded()
        guard let foreground = cardForegroundView, let main = mainStackView, let actions = actionRowView else {
            return ["missing content"]
        }
        var issues = LayoutAudit.clippedViews(in: main, container: foreground)
            + LayoutAudit.clippedViews(in: actions, container: foreground)
        if main.frame.minY + 0.5 < actions.frame.maxY {
            issues.append("content overlaps action row")
        }
        return issues
    }
    public var threadTopicTextForTesting: String? { threadTopicRow?.isHidden == false ? threadTopicLabel?.stringValue : nil }
    public var threadTopicRowFrameForTesting: NSRect? {
        guard let threadTopicRow, !threadTopicRow.isHidden else { return nil }
        layoutSubtreeIfNeeded()
        return convert(threadTopicRow.bounds, from: threadTopicRow)
    }
    /// Frames, in card coordinates, of the visible rows stacked in the card's main column.
    public var mainStackRowFramesForTesting: [NSRect] {
        layoutSubtreeIfNeeded()
        return (mainStackView?.arrangedSubviews ?? []).filter { !$0.isHidden }.map { convert($0.bounds, from: $0) }
    }
    public var muteButtonTitleForTesting: String { muteButton.title }
    public var muteButtonToolTipForTesting: String? { muteButton.toolTip }
    public var secondaryLabelAlphaForTesting: CGFloat { secondaryLabelAlphaValue }
    public var isMessageListScrolledToBottomForTesting: Bool {
        guard let sv = expandedScrollViewRef, let doc = sv.documentView else { return false }
        layoutSubtreeIfNeeded()
        let maxY = max(0, doc.bounds.height - sv.contentView.bounds.height)
        return maxY <= 0.5 || abs(sv.contentView.bounds.origin.y - maxY) <= 2.0
    }
    public var mainContentAlphaForTesting: CGFloat { mainStackView?.alphaValue ?? alphaValue }
    public var isExpandedForTesting: Bool { isExpanded }
    public var expandButtonForTesting: PillActionButton? { expandButton }
    public var foregroundContainerForTesting: NSView? { cardForegroundView }
    public var hasActiveShimmerAnimationForTesting: Bool {
        summaryBadgePill?.layer?.animation(forKey: "summaryShimmer") != nil
    }
    public func applyDecay(alpha: CGFloat) {
        currentDecayAlpha = max(0.2, min(1.0, alpha))
        mainStackView?.alphaValue = currentDecayAlpha
    }
    public func applySwipeOffsetForTesting(_ offset: CGFloat) {
        applySwipeVisualOffset(offset, animated: false)
    }
    public func setAnimationsPaused(_ paused: Bool) {
        guard animationsPaused != paused else { return }
        animationsPaused = paused
        syncAnimations(motionInput: motionInputProvider())
    }
    public func toggleExpandForTesting() { toggleExpanded() }
    package func setTrackingContextMenuForTesting(_ menu: NSMenu?) {
        trackingContextMenu = menu
    }
    package func performContextToggleExpandForTesting() {
        contextToggleExpand()
    }
    public func simulateSwipeForTesting(deltaX: CGFloat, deltaY: CGFloat) {
        let action = SwipeTriagePolicy.evaluate(
            accumulatedDeltaX: Double(deltaX),
            accumulatedDeltaY: Double(deltaY),
            allowSnooze: onSnooze != nil
        )
        dispatchSwipeAction(action)
    }

    private var isHovered = false {
        didSet {
            updateAppearance()
            updateActionRowAlpha()
            applyVisualDecay(now: nowProvider())
        }
    }

    public init(
        frame: NSRect,
        card: ChannelCard,
        isHighlighted: Bool,
        scale: CardScale,
        isDense: Bool = false,
        isExpanded: Bool = false,
        animationsPaused: Bool = false,
        fontMultiplier: Double = 1.0,
        useDeepLinkOnCardClick: Bool = true,
        privacyModeEnabled: Bool = false,
        mentionMatcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        mentionRule: MentionRule = MentionRule(),
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        snoozeOptionsProvider: (@MainActor () -> [(title: String, wakeAt: Date)])? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        calendar: Calendar = .autoupdatingCurrent,
        onActivate: @escaping (Bool) -> Void,
        onDismiss: @escaping () -> Void,
        onMute: @escaping (RoomRuleTarget) -> Void,
        onMuteTemporarily: ((RoomRuleTarget, TimeInterval) -> Void)? = nil,
        onTogglePin: @escaping () -> Void,
        onToggleVIP: ((RoomRuleTarget) -> Void)? = nil,
        onSnooze: ((SnoozeSchedule) -> Void)? = nil,
        onOpenAttachmentLink: @escaping (URL) -> Void,
        onToggleExpand: (() -> Void)? = nil
    ) {
        self.card = card
        self.isHighlighted = isHighlighted
        self.scale = scale
        self.isDense = isDense
        self.isExpanded = isExpanded
        self.animationsPaused = animationsPaused
        self.fontMultiplier = fontMultiplier
        self.useDeepLinkOnCardClick = useDeepLinkOnCardClick
        self.privacyModeEnabled = privacyModeEnabled
        self.mentionRule = mentionRule
        self.mentionBuilder = MentionAttributedTextBuilder(matcher: mentionMatcher, rule: mentionRule)
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.snoozeOptionsProvider = snoozeOptionsProvider ?? { BoardFormatters.contextualSnoozeOptions(now: nowProvider(), calendar: calendar) }
        self.nowProvider = nowProvider
        self.calendar = calendar
        self.onActivate = onActivate
        self.onDismiss = onDismiss
        self.onMute = onMute
        self.onMuteTemporarily = onMuteTemporarily
        self.onTogglePin = onTogglePin
        self.onToggleVIP = onToggleVIP
        self.onSnooze = onSnooze
        self.onOpenAttachmentLink = onOpenAttachmentLink
        self.onToggleExpand = onToggleExpand
        super.init(frame: frame)

        let initialMotion = self.motionInputProvider()
        self.lastIncreaseContrast = initialMotion.increaseContrast
        self.lastReduceTransparency = initialMotion.reduceTransparency
        self.lastDifferentiateWithoutColor = initialMotion.differentiateWithoutColor
        self.accessibilitySummary = DefaultBoardPresenter.cardAccessibilitySummary(
            for: card,
            privacyModeEnabled: privacyModeEnabled
        )
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        updateAppearance()
        buildContent()
    }

    private func patchMessagesIfPossible(_ next: ChannelCard) -> Bool {
        guard card.id == next.id, card.channelId == next.channelId, card.title == next.title,
              card.thread == next.thread else { return false }
        let priority = next.highestPriority
        guard card.highestPriority == priority else { return false }
        let old = card.messages
        let new = next.messages
        if old == new && card.overflowMessageCount == next.overflowMessageCount { return true }
        guard !privacyModeEnabled, !isExpanded else { return false }
        let limit = scale.maxMessagesToShow(isDense: isDense)
        let count = min(limit, new.count)
        guard count == min(limit, old.count), messageFields.count == count,
              (old.count > limit) == (new.count > limit) else { return false }

        // A fixed slot keeps its font and line limit. Validate every row before mutating any.
        for index in 0..<count where old[index] != new[index] {
            guard old[index].attachment == nil, new[index].attachment == nil,
                  old[index].repeatCount == 1, new[index].repeatCount == 1 else { return false }
        }
        if card.totalMessageCount != next.totalMessageCount {
            guard let countLabel, next.totalMessageCount > 1 else { return false }
            let previousWidth = ceil(countLabel.intrinsicContentSize.width)
            countLabel.stringValue = "\(next.totalMessageCount)건"
            topRowSingleLineWidth += ceil(countLabel.intrinsicContentSize.width) - previousWidth
            guard (topRowSingleLineWidth > frame.width - 2 * scale.padding) == isTopRowStacked else { return false }
        }
        if old.count != new.count, let expandButton {
            let hidden = new.count - limit
            expandButton.setTitle("이전 메시지 \(hidden)건 펼치기", toolTip: "숨겨진 이전 메시지 \(hidden)건 펼치기")
        }
        for index in 0..<count where old[index] != new[index] {
            let slot = count - 1 - index
            let msg = new[index]
            let label = messageFields[slot].label
            label.attributedStringValue = formatMessageAttributedString(
                message: msg, displayBody: msg.cleanBody, fontSize: messageFontSize(primary: index == 0),
                isPrimary: index == 0, isBotCard: priority == .bot, showTimeCue: count > 1,
                maxLines: label.maximumNumberOfLines
            )
            messageFields[slot] = MessageField(label: label, id: msg.id, timeCue: count > 1 ? msg.deliveredDate : nil)
        }
        return true
    }

    private func messageFontSize(primary: Bool) -> CGFloat {
        let size = scale.bodyFontSize(multiplier: fontMultiplier, isDense: isDense)
        return primary ? size : min(size, max(scaledFontFloor(12), size - 3))
    }

    public func configure(
        frame: NSRect,
        card: ChannelCard,
        isHighlighted: Bool,
        scale: CardScale,
        isDense: Bool,
        isExpanded: Bool,
        fontMultiplier: Double,
        useDeepLinkOnCardClick: Bool,
        privacyModeEnabled: Bool = false,
        mentionMatcher: any MentionRangeMatching,
        mentionRule: MentionRule,
        onToggleExpand: (() -> Void)? = nil
    ) {
        if privacyModeEnabled {
            trackingContextMenu?.withdrawNotificationContent()
            trackingContextMenu = nil
        }
        let wasNarrow = (self.frame.width < 360)
        if self.frame != frame {
            self.frame = frame
        }
        let isNowNarrow = (frame.width < 360)
        let sameLayout = self.scale == scale
            && self.card.messages.first?.channelId == card.messages.first?.channelId
            && self.card.messages.first?.accountDiscriminator == card.messages.first?.accountDiscriminator
            && self.isDense == isDense
            && self.isExpanded == isExpanded
            && abs(self.fontMultiplier - fontMultiplier) < 0.001
            && self.useDeepLinkOnCardClick == useDeepLinkOnCardClick
            && self.privacyModeEnabled == privacyModeEnabled
            && self.mentionRule == mentionRule
            && wasNarrow == isNowNarrow
            && (topRowSingleLineWidth > frame.width - 2 * scale.padding) == isTopRowStacked

        if let onToggleExpand {
            self.onToggleExpand = onToggleExpand
        }

        let motionNow = motionInputProvider()
        let motionChanged = (lastIncreaseContrast != motionNow.increaseContrast)
            || (lastReduceTransparency != motionNow.reduceTransparency)
            || (lastDifferentiateWithoutColor != motionNow.differentiateWithoutColor)
        if motionChanged {
            lastIncreaseContrast = motionNow.increaseContrast
            lastReduceTransparency = motionNow.reduceTransparency
            lastDifferentiateWithoutColor = motionNow.differentiateWithoutColor
            formattedMessageCache.removeAll()
        }

        if sameLayout && !motionChanged && patchMessagesIfPossible(card) {
            let metaChanged = (self.card != card) || (self.isHighlighted != isHighlighted)
            self.card = card
            self.isHighlighted = isHighlighted
            if metaChanged {
                self.accessibilitySummary = DefaultBoardPresenter.cardAccessibilitySummary(
                    for: card,
                    privacyModeEnabled: privacyModeEnabled
                )
                self.patchDynamicCardState()
            } else {
                self.updateAppearance()
            }
            self.updateRelativeTime()
            self.refreshOpenActionHint()
            self.syncHoverFromCursor()
            return
        }

        self.card = card
        self.isHighlighted = isHighlighted
        self.scale = scale
        self.isDense = isDense
        self.isExpanded = isExpanded
        if abs(self.fontMultiplier - fontMultiplier) >= 0.001
            || (privacyModeEnabled && !self.privacyModeEnabled) {
            self.formattedMessageCache.removeAll()
        }
        self.fontMultiplier = fontMultiplier
        self.useDeepLinkOnCardClick = useDeepLinkOnCardClick
        self.privacyModeEnabled = privacyModeEnabled
        if self.mentionRule != mentionRule {
            self.mentionRule = mentionRule
            self.mentionBuilder = MentionAttributedTextBuilder(matcher: mentionMatcher, rule: mentionRule)
            self.formattedMessageCache.removeAll()
        }
        self.accessibilitySummary = DefaultBoardPresenter.cardAccessibilitySummary(
            for: card,
            privacyModeEnabled: privacyModeEnabled
        )
        self.updateAppearance()
        self.rebuildContent()
        self.syncHoverFromCursor()
        self.window?.invalidateCursorRects(for: self)
    }

    public func contextMenuForTesting() -> NSMenu {
        buildContextMenu()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        copyFeedbackWorkItem.cancel()
    }

    func refreshMessageTimestamps() {
        for field in messageFields {
            guard let timeCue = field.timeCue else { continue }
            let label = field.label
            let time = BoardFormatters.formatTime(timeCue, calendar: calendar)
            guard !label.stringValue.hasPrefix(time) else { continue }
            let text = NSMutableAttributedString(attributedString: label.attributedStringValue)
            // BoardFormatters.formatTime renders a fixed-width HH:mm prefix.
            text.replaceCharacters(in: NSRange(location: 0, length: time.utf16.count), with: time)
            label.attributedStringValue = text
        }
    }

    public func updateRelativeTime(now: Date? = nil, calendar: Calendar? = nil) {
        let resolvedNow = now ?? nowProvider()
        let resolvedCalendar = calendar ?? self.calendar
        let latestDate = card.latestDate ?? resolvedNow
        let earliestP1Date = card.earliestHighPriorityDate
        let info = BoardTimeAndDecay.formatCardTimeText(
            date: latestDate,
            priority: card.highestPriority,
            earliestHighPriorityDate: earliestP1Date,
            scale: scale,
            isTest: card.containsOnlyTest,
            now: resolvedNow,
            calendar: resolvedCalendar
        )
        let motionInput = motionInputProvider()
        let highContrast = motionInput.increaseContrast
        let diffWithoutColor = motionInput.differentiateWithoutColor
        if lastIncreaseContrast != highContrast || lastReduceTransparency != motionInput.reduceTransparency {
            lastIncreaseContrast = highContrast
            lastReduceTransparency = motionInput.reduceTransparency
            lastDifferentiateWithoutColor = diffWithoutColor
            updateAppearance()
        }
        let secAlpha: CGFloat = highContrast ? 0.88 : 0.64
        secondaryLabelAlphaValue = secAlpha
        let displayTimeText = (info.isOverdue && diffWithoutColor)
            ? "지연 · \(info.text)"
            : info.text
        if timeLabel.stringValue != displayTimeText {
            timeLabel.stringValue = displayTimeText
        }
        let fullTimeTip = BoardFormatters.formatFullDateTime(latestDate, calendar: resolvedCalendar)
        if timeLabel.toolTip != fullTimeTip {
            timeLabel.toolTip = fullTimeTip
        }
        let targetTimeColor = info.isOverdue
            ? NSColor.systemYellow
            : BoardColors.textWhite(alpha: secAlpha)
        if timeLabel.textColor != targetTimeColor {
            timeLabel.textColor = targetTimeColor
        }
        applyVisualDecay(now: resolvedNow)
    }

    private func applyVisualDecay(now: Date) {
        guard let mainStackView else { return }
        let motionInput = motionInputProvider()
        let targetAlpha = CGFloat(
            BoardTimeAndDecay.visualDecayAlpha(
                latestDate: card.latestDate,
                isPinned: card.isPinned,
                highestPriority: card.highestPriority,
                isHovered: isHovered,
                increaseContrast: motionInput.increaseContrast,
                now: now
            )
        )
        currentDecayAlpha = targetAlpha
        guard abs(mainStackView.alphaValue - targetAlpha) >= 0.001 else { return }
        if MotionPolicy.shouldReduceMotion(input: motionInput) || window == nil {
            mainStackView.alphaValue = targetAlpha
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                mainStackView.animator().alphaValue = targetAlpha
            }
        }
    }

    public func triggerBorderPulse() {
        guard allowsAnimations(motionInput: motionInputProvider()),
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
        switch card.highestPriority {
        case .mention: return 1.8
        case .dm: return 1.6
        case .group: return card.isPinned ? 1.6 : (isHighlighted ? 1.4 : 1.0)
        case .bot: return card.isPinned ? 1.5 : 1.0
        }
    }

    private func updateActionRowAlpha() {
        guard let actionRowView else { return }
        let motionInput = motionInputProvider()
        let idleAlpha: CGFloat = motionInput.increaseContrast ? 0.78 : 0.42
        let targetAlpha: CGFloat = isHovered ? 1.0 : idleAlpha
        guard abs(actionRowView.alphaValue - targetAlpha) >= 0.001 else { return }
        if MotionPolicy.shouldReduceMotion(input: motionInput) || window == nil {
            actionRowView.alphaValue = targetAlpha
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            actionRowView.animator().alphaValue = targetAlpha
        }
    }

    private func copyLatestPayload(preferAttachmentLink: Bool = true) {
        guard canCopyContent, let latest = card.messages.first else { return }
        let link = preferAttachmentLink ? latest.attachment?.validLinkURL : nil
        let payload = link?.absoluteString ?? MessageCopy.text(for: latest, conversationTitle: card.title)

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload, forType: .string)
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)

        copyFeedbackWorkItem.cancel()
        let isCompactCopy = (scale == .compact || isDense || bounds.width < 480)
        let animated = !MotionPolicy.shouldReduceMotion(input: motionInputProvider())
        copyButton.setLeadingSymbol("checkmark", animated: animated)
        copyButton.setTitle(isCompactCopy ? nil : (link != nil ? "링크 복사됨" : "복사됨"))
        let restore = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let restoreAnimated = !MotionPolicy.shouldReduceMotion(input: self.motionInputProvider())
                self.copyButton.setLeadingSymbol("doc.on.doc", animated: restoreAnimated)
                self.copyButton.setTitle(nil)
            }
        }
        copyFeedbackWorkItem.replace(with: restore)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: restore)
    }

    public func buildSnoozeMenuForTesting() -> NSMenu {
        buildSnoozeMenu()
    }

    private func buildSnoozeMenu() -> NSMenu {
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
            item.representedObject = SnoozeSchedule.after(sec)
            menu.addItem(item)
        }
        let contextual = snoozeOptionsProvider()
        if !contextual.isEmpty {
            menu.addItem(.separator())
            for entry in contextual {
                let item = NSMenuItem(title: entry.title, action: #selector(cardSnoozeOptionSelected(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = SnoozeSchedule.at(entry.wakeAt)
                menu.addItem(item)
            }
        }
        return menu
    }

    private func showSnoozeMenu() {
        let menu = buildSnoozeMenu()
        trackingContextMenu = menu
        let desiredY = snoozeButton.bounds.height + 6 + menu.size.height
        if let win = window, let screen = win.screen {
            let buttonFrameInWindow = snoozeButton.convert(snoozeButton.bounds, to: nil)
            let buttonFrameOnScreen = win.convertToScreen(buttonFrameInWindow)
            let spaceAbove = screen.visibleFrame.maxY - buttonFrameOnScreen.maxY
            if spaceAbove < menu.size.height + 12 {
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: snoozeButton)
                trackingContextMenu = nil
                snoozeButton.syncHoverFromCursor()
                syncHoverFromCursor()
                return
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: desiredY), in: snoozeButton)
        trackingContextMenu = nil
        snoozeButton.syncHoverFromCursor()
        syncHoverFromCursor()
    }

    @objc private func cardSnoozeOptionSelected(_ sender: NSMenuItem) {
        guard let schedule = sender.representedObject as? SnoozeSchedule else { return }
        onSnooze?(schedule)
    }

    private func allowsAnimations(motionInput: AccessibilityMotionInput) -> Bool {
        !animationsPaused && !MotionPolicy.shouldReduceMotion(input: motionInput)
    }

    func syncAnimations(motionInput: AccessibilityMotionInput) {
        let allowsAnimation = allowsAnimations(motionInput: motionInput)
        for preview in mediaViews {
            preview.animates = allowsAnimation
        }
        if !allowsAnimation {
            layer?.removeAnimation(forKey: "priorityPulse")
        }
        syncSummaryShimmer(allowsAnimation: allowsAnimation)
    }

    private func updateAppearance() {
        let prio = card.highestPriority
        let motionInput = motionInputProvider()
        syncAnimations(motionInput: motionInput)
        let contrastBoost: CGFloat = motionInput.increaseContrast ? 0.15 : 0
        // Eliminate idle double-blended overdraw; cardForegroundView owns background tint.
        layer?.backgroundColor = nil
        layer?.borderWidth = baseBorderWidth()
        let tintColor: NSColor?
        let tintWeight: CGFloat
        switch prio {
        case .mention:
            layer?.borderColor = NSColor.systemOrange.withAlphaComponent(min(1.0, (isHovered ? 0.95 : 0.85) + contrastBoost)).cgColor
            tintColor = .systemOrange
            tintWeight = isHovered ? 0.24 : 0.16
        case .dm:
            layer?.borderColor = NSColor.systemBlue.withAlphaComponent(min(1.0, (isHovered ? 0.95 : 0.82) + contrastBoost)).cgColor
            tintColor = .systemBlue
            tintWeight = isHovered ? 0.22 : 0.15
        case .group:
            if card.isPinned {
                layer?.borderColor = NSColor.systemYellow.withAlphaComponent(min(1.0, (isHovered ? 0.85 : 0.58) + contrastBoost)).cgColor
                tintColor = .systemYellow
                tintWeight = isHovered ? 0.16 : 0.10
            } else if isHighlighted {
                layer?.borderColor = BoardColors.textWhite(alpha: min(1.0, (isHovered ? 0.42 : 0.30) + contrastBoost)).cgColor
                tintColor = .white
                tintWeight = isHovered ? 0.14 : 0.09
            } else {
                layer?.borderColor = BoardColors.textWhite(alpha: min(1.0, (isHovered ? 0.26 : 0.15) + contrastBoost)).cgColor
                tintColor = .white
                tintWeight = isHovered ? 0.11 : 0.06
            }
        case .bot:
            if card.isPinned {
                layer?.borderColor = NSColor.systemYellow.withAlphaComponent(min(1.0, (isHovered ? 0.80 : 0.52) + contrastBoost)).cgColor
                tintColor = .systemYellow
                tintWeight = isHovered ? 0.14 : 0.08
            } else {
                layer?.borderColor = BoardColors.textWhite(alpha: min(1.0, (isHovered ? 0.18 : 0.09) + contrastBoost)).cgColor
                tintColor = .white
                tintWeight = isHovered ? 0.08 : 0.04
            }
        }
        if let cardForegroundView {
            let baseFill = NSColor(calibratedWhite: 0.11, alpha: motionInput.reduceTransparency ? 1.0 : 0.90)
            let resolvedFill = tintColor.flatMap { baseFill.blended(withFraction: tintWeight, of: $0) } ?? baseFill
            cardForegroundView.layer?.backgroundColor = resolvedFill.cgColor
        }
    }

    private func patchDynamicCardState() {
        updateAppearance()

        let prio = card.highestPriority
        if let stripe = accentStripeView {
            let stripeColor: NSColor?
            switch prio {
            case .mention: stripeColor = NSColor.systemOrange
            case .dm: stripeColor = NSColor.systemBlue
            case .group, .bot: stripeColor = card.isPinned ? NSColor.systemYellow : nil
            }
            stripe.isHidden = (stripeColor == nil)
            if let stripeColor {
                stripe.layer?.backgroundColor = stripeColor.withAlphaComponent(0.92).cgColor
            }
        }

        pinBadgeView?.isHidden = !card.isPinned
        vipBadgeView?.isHidden = !card.isVIP
        updateBadgeRowVisibility()

        pinButton?.setLeadingSymbol(card.isPinned ? "pin.fill" : "pin", animated: false)
        pinButton?.toolTip = card.isPinned ? "상단 고정 해제" : "상단에 고정 (모두 지우기·자동 정리에서 보호)"

        updateSummaryStripInPlace()
        layoutSubtreeIfNeeded()
    }

    /// Without a visible badge, nothing gives the badge line a height, so it could take all the spare height of the card.
    private func updateBadgeRowVisibility() {
        guard let badgeRowView else { return }
        // The last view is the trailing spacer.
        badgeRowView.isHidden = badgeRowView.arrangedSubviews.dropLast().allSatisfy(\.isHidden)
    }

    private func toggleExpanded() {
        if let onToggleExpand {
            onToggleExpand()
        } else {
            isExpanded.toggle()
            rebuildContent()
        }
    }

    func refreshOpenActionHint() {
        guard let label = openHintLabel else { return }
        let opening = roomOpening
        let title = "클릭하여 \(opening.click ? roomOpenTitle : "메신저 열기")"
        let details = opening.click
            ? (card.isThread ? "해당 글타래로 이동합니다" : "해당 대화방으로 이동합니다")
            : "두레이 메신저를 엽니다"
        let toolTip = opening.click == opening.optionClick ? details
            : "\(details) (⌥클릭: \(opening.optionClick ? roomOpenTitle : "재로딩 없이 메신저 열기"))"
        if label.stringValue != title { label.stringValue = title }
        if label.toolTip != toolTip { label.toolTip = toolTip }
    }

    private func rebuildContent() {
        contentRebuildCountForTesting += 1
        openHintLabel = nil
        var reusable: [UUID: NSTextField] = [:]
        if !privacyModeEnabled {
            for field in messageFields {
                field.label.removeFromSuperview()
                reusable[field.id] = field.label
            }
        }
        messageFields.removeAll(keepingCapacity: true)
        countLabel = nil
        muteButton?.isEnabled = false
        // A detached link can still receive a press from an accessibility client that retained it.
        for box in clickableAttachmentBoxes { box.onTap = nil }
        clickableAttachmentBoxes.removeAll()
        mediaViews.forEach { $0.animates = false }
        mediaViews.removeAll(keepingCapacity: true)
        expandButton = nil
        expandedScrollViewRef = nil
        mainStackView = nil
        topRowView = nil
        badgeRowView = nil
        pinBadgeView = nil
        pinBadgeLabelView = nil
        threadBadgeView = nil
        titleLabelView = nil
        threadTopicLabel = nil
        threadTopicRow = nil
        vipBadgeView = nil
        actionRowView = nil
        summaryBadgeLabel = nil
        summaryBadgePill = nil
        summaryActionTagPill = nil
        summaryActionTagLabel = nil
        summaryLabel = nil
        summaryStripContainer = nil
        swipeUnderlayView = nil
        cardForegroundView = nil
        swipeDismissLabel = nil
        swipeSnoozeLabel = nil
        accentStripeView = nil
        for subview in subviews {
            subview.removeFromSuperview()
        }
        buildContent(reusing: reusable)
    }

    private func buildContent(reusing oldFields: consuming [UUID: NSTextField] = [:]) {
        var reusable = oldFields
        let pad = scale.padding
        let prio = card.highestPriority

        let underlay = NSView()
        underlay.translatesAutoresizingMaskIntoConstraints = false
        underlay.wantsLayer = true
        underlay.layer?.cornerRadius = 14
        underlay.layer?.cornerCurve = .continuous
        underlay.isHidden = true
        addSubview(underlay)
        self.swipeUnderlayView = underlay

        let badgeFontSize = round(12 * CGFloat(fontMultiplier))
        let dismissBadge = NSTextField(labelWithString: "✓ 확인 처리")
        dismissBadge.translatesAutoresizingMaskIntoConstraints = false
        dismissBadge.font = NSFont.systemFont(ofSize: badgeFontSize, weight: .bold)
        dismissBadge.textColor = NSColor.systemBlue.blended(withFraction: 0.35, of: .white) ?? .white
        dismissBadge.alphaValue = 0
        underlay.addSubview(dismissBadge)
        self.swipeDismissLabel = dismissBadge

        let snoozeBadge = NSTextField(labelWithString: "30분 뒤 알림")
        snoozeBadge.translatesAutoresizingMaskIntoConstraints = false
        snoozeBadge.font = NSFont.systemFont(ofSize: badgeFontSize, weight: .bold)
        snoozeBadge.textColor = NSColor.systemOrange.blended(withFraction: 0.30, of: .white) ?? .white
        snoozeBadge.alphaValue = 0
        underlay.addSubview(snoozeBadge)
        self.swipeSnoozeLabel = snoozeBadge

        let foreground = NSView()
        foreground.translatesAutoresizingMaskIntoConstraints = false
        foreground.wantsLayer = true
        foreground.layer?.cornerRadius = 14
        foreground.layer?.cornerCurve = .continuous
        foreground.layer?.masksToBounds = true
        addSubview(foreground)
        self.cardForegroundView = foreground
        updateAppearance()

        NSLayoutConstraint.activate([
            underlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            underlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            underlay.topAnchor.constraint(equalTo: topAnchor),
            underlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            dismissBadge.leadingAnchor.constraint(equalTo: underlay.leadingAnchor, constant: 16),
            dismissBadge.centerYAnchor.constraint(equalTo: underlay.centerYAnchor),
            snoozeBadge.trailingAnchor.constraint(equalTo: underlay.trailingAnchor, constant: -16),
            snoozeBadge.centerYAnchor.constraint(equalTo: underlay.centerYAnchor),

            foreground.leadingAnchor.constraint(equalTo: leadingAnchor),
            foreground.trailingAnchor.constraint(equalTo: trailingAnchor),
            foreground.topAnchor.constraint(equalTo: topAnchor),
            foreground.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let stripeColor: NSColor?
        switch prio {
        case .mention: stripeColor = NSColor.systemOrange
        case .dm: stripeColor = NSColor.systemBlue
        case .group, .bot: stripeColor = card.isPinned ? NSColor.systemYellow : nil
        }
        let stripe = NSView()
        stripe.translatesAutoresizingMaskIntoConstraints = false
        stripe.wantsLayer = true
        stripe.layer?.backgroundColor = (stripeColor ?? NSColor.clear).withAlphaComponent(0.92).cgColor
        stripe.isHidden = (stripeColor == nil)
        foreground.addSubview(stripe)
        self.accentStripeView = stripe
        NSLayoutConstraint.activate([
            stripe.leadingAnchor.constraint(equalTo: foreground.leadingAnchor),
            stripe.topAnchor.constraint(equalTo: foreground.topAnchor),
            stripe.bottomAnchor.constraint(equalTo: foreground.bottomAnchor),
            stripe.widthAnchor.constraint(equalToConstant: 3.5),
        ])

        let highContrast = motionInputProvider().increaseContrast
        let threadParts = card.threadComponents

        var topRowViews: [NSView] = []

        let (pinBadge, pinLbl) = makePillWithLabel(
            symbolName: "pin.fill",
            text: "고정",
            background: NSColor.systemYellow.withAlphaComponent(0.28),
            textColor: NSColor.systemYellow
        )
        pinBadge.isHidden = !card.isPinned
        self.pinBadgeView = pinBadge
        self.pinBadgeLabelView = pinLbl
        topRowViews.append(pinBadge)

        let vipBadge = makePill(
            text: "VIP",
            background: NSColor.systemIndigo.withAlphaComponent(0.36),
            textColor: NSColor.systemIndigo.blended(withFraction: 0.45, of: .white) ?? .white
        )
        vipBadge.isHidden = !card.isVIP
        self.vipBadgeView = vipBadge
        topRowViews.append(vipBadge)

        if let badgeText = prio.badgeText {
            let badgeColor: NSColor
            switch prio {
            case .mention: badgeColor = NSColor.systemOrange
            case .dm: badgeColor = NSColor.systemBlue
            case .bot: badgeColor = BoardColors.textWhite(alpha: 0.20)
            case .group: badgeColor = NSColor.systemGray
            }
            topRowViews.append(makePill(text: badgeText, background: badgeColor, textColor: BoardColors.textPrimary))
        }

        if threadParts != nil {
            let (tBadge, _) = makePillWithLabel(
                symbolName: "bubble.left.and.text.bubble.right.fill",
                text: "글타래",
                background: NSColor.systemTeal.withAlphaComponent(highContrast ? 0.34 : 0.22),
                textColor: NSColor.systemTeal.blended(withFraction: 0.50, of: .white) ?? .white
            )
            self.threadBadgeView = tBadge
            topRowViews.append(tBadge)
        }

        let displayedTitle = ChannelTitleFormatter.displayTitle(threadParts?.parentRoom ?? card.title)
        let titleLabel = BitmapTextField(wrappingLabelWithString: displayedTitle)
        titleLabel.font = NSFont.systemFont(ofSize: scale.titleFontSize(multiplier: fontMultiplier, isDense: isDense), weight: .bold)
        titleLabel.textColor = prio == .bot ? BoardColors.textWhite(alpha: 0.84) : BoardColors.textPrimary
        titleLabel.usesSingleLineMode = (scale.titleMaxLines == 1)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = scale.titleMaxLines
        titleLabel.isSelectable = false
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.titleLabelView = titleLabel
        topRowViews.append(titleLabel)

        if card.totalMessageCount > 1 {
            let badge = makePillWithLabel(
                text: "\(card.totalMessageCount)건",
                background: BoardColors.textWhite(alpha: 0.18),
                textColor: BoardColors.textWhite(alpha: 0.92)
            )
            countLabel = badge.label
            topRowViews.append(badge.container)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topRowViews.append(spacer)

        let timeFontSize = scale.timeFontSize(multiplier: fontMultiplier, isDense: isDense)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: timeFontSize, weight: .medium)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        updateRelativeTime(now: nowProvider(), calendar: calendar)
        topRowViews.append(timeLabel)

        let topRowSpacing: CGFloat = 8
        let badgeViews = topRowViews.filter { $0 !== titleLabel && $0 !== spacer && $0 !== timeLabel }
        // Hidden pin/VIP badges count too, so toggling them in place never overflows a single-line row.
        let badgeWidth = badgeViews.reduce(CGFloat(0)) { $0 + ceil($1.fittingSize.width) + topRowSpacing }
        let titleMinWidth = min(ceil(titleLabel.intrinsicContentSize.width), ceil(titleLabel.font?.pointSize ?? 13) * 4)
        // Relative time text grows as it ages ("방금 전" → "59분 전"); reserve headroom so the decision holds.
        let timeWidth = ceil(timeLabel.intrinsicContentSize.width * 1.2)
        topRowSingleLineWidth = badgeWidth + titleMinWidth + topRowSpacing + timeWidth
        isTopRowStacked = topRowSingleLineWidth > frame.width - 2 * pad

        let topRow: NSStackView
        if isTopRowStacked {
            let badgeSpacer = NSView()
            badgeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let badgeRow = NSStackView(views: badgeViews + [badgeSpacer])
            badgeRow.orientation = .horizontal
            badgeRow.alignment = .centerY
            badgeRow.spacing = topRowSpacing
            badgeRow.detachesHiddenViews = true
            badgeRowView = badgeRow
            updateBadgeRowVisibility()
            let titleRow = NSStackView(views: [titleLabel, spacer, timeLabel])
            titleRow.orientation = .horizontal
            titleRow.alignment = .centerY
            titleRow.spacing = topRowSpacing
            topRow = NSStackView(views: [badgeRow, titleRow])
            topRow.orientation = .vertical
            topRow.alignment = .leading
            topRow.spacing = 4
            badgeRow.widthAnchor.constraint(equalTo: topRow.widthAnchor).isActive = true
            titleRow.widthAnchor.constraint(equalTo: topRow.widthAnchor).isActive = true
        } else {
            topRow = NSStackView(views: topRowViews)
            topRow.orientation = .horizontal
            topRow.alignment = .centerY
            topRow.spacing = topRowSpacing
        }
        topRow.detachesHiddenViews = true
        topRow.setContentCompressionResistancePriority(.required, for: .vertical)
        self.topRowView = topRow

        let persistentSummaryBox = makePersistentSummaryStripView()
        updateSummaryStripInPlace()
        syncSummaryShimmer(allowsAnimation: allowsAnimations(motionInput: motionInputProvider()))

        var verticalViews: [NSView] = [topRow]
        if let threadParts, !privacyModeEnabled {
            let topicRow = makeThreadTopicRow(topic: ChannelTitleFormatter.displayTitle(threadParts.threadTopic), highContrast: highContrast)
            verticalViews.append(topicRow)
        }
        verticalViews.append(persistentSummaryBox)

        let maxMessagesToShow = scale.maxMessagesToShow(isDense: isDense)
        var expandControl: PillActionButton?
        if !privacyModeEnabled && card.messages.count > maxMessagesToShow {
            let hiddenCount = card.messages.count - maxMessagesToShow
            let btn = PillActionButton(
                title: isExpanded ? "메시지 접기" : "이전 메시지 \(hiddenCount)건 펼치기",
                leadingSymbol: isExpanded ? "chevron.up" : "chevron.down",
                fontSize: max(scaledFontFloor(10), timeFontSize - 1),
                iconSize: max(scaledFontFloor(9), timeFontSize - 2),
                height: isDense ? 20 : 22,
                horizontalPadding: 8,
                cornerRadius: 7,
                baseAlpha: 0.12,
                hoverAlpha: 0.24,
                borderAlpha: 0.20,
                toolTip: isExpanded ? "메시지 목록 접기" : "숨겨진 이전 메시지 \(hiddenCount)건 펼치기",
                onTap: { [weak self] in
                    self?.toggleExpanded()
                }
            )
            expandButton = btn
            expandControl = btn
            verticalViews.append(btn)
        }

        let bodyFontSize = scale.bodyFontSize(multiplier: fontMultiplier, isDense: isDense)
        let bodyMaxLines = scale.bodyMaxLines(isDense: isDense)
        var messageViews: [NSView] = []

        if privacyModeEnabled {
            messagePreviewCache.removeAll()
            let maskedLabel = NSTextField(labelWithString: "새 메시지 \(card.totalMessageCount)건")
            maskedLabel.font = NSFont.systemFont(ofSize: bodyFontSize, weight: .medium)
            maskedLabel.textColor = BoardColors.textWhite(alpha: highContrast ? 0.92 : 0.78)
            messageViews.append(maskedLabel)
        } else {
            let visibleMessages: [DoorayNotification] = isExpanded
                ? Array(card.messages.reversed())
                : Array(card.messages.prefix(maxMessagesToShow).reversed())

            if isExpanded && card.overflowMessageCount > 0 {
                let overflowLabel = NSTextField(labelWithString: "이전 메시지 \(card.overflowMessageCount)건 생략됨")
                overflowLabel.font = NSFont.systemFont(ofSize: max(scaledFontFloor(11), bodyFontSize - 2.5), weight: .medium)
                overflowLabel.textColor = BoardColors.textWhite(alpha: highContrast ? 0.88 : 0.64)
                messageViews.append(overflowLabel)
            }

            var visiblePreviewIDs: Set<UUID> = []
            for (msgIdx, msg) in visibleMessages.enumerated() {
                if msgIdx > 0 {
                    let sep = NSView()
                    sep.translatesAutoresizingMaskIntoConstraints = false
                    sep.wantsLayer = true
                    sep.layer?.backgroundColor = BoardColors.textWhite(alpha: 0.08).cgColor
                    sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
                    messageViews.append(sep)
                }

                let isPrimaryMsg = (msgIdx == visibleMessages.count - 1)
                let attachment = msg.attachment
                let previewImage: NSImage?
                if let data = attachment?.previewData {
                    visiblePreviewIDs.insert(msg.id)
                    previewImage = messagePreviewImage(for: msg.id, data: data)
                } else {
                    previewImage = nil
                }
                let displayBody = previewImage != nil && msg.hasMediaPlaceholder ? "" : msg.cleanBody
                let richAttachment = attachment.flatMap { attachment -> NotificationAttachment? in
                    guard attachment.hasContent else { return nil }
                    if attachment.previewData == nil || attachment.title?.isEmpty == false
                        || attachment.text?.isEmpty == false || attachment.validLinkURL != nil || attachment.extraCount > 0 {
                        return attachment
                    }
                    return nil
                }
                let hasAttachment = richAttachment != nil || previewImage != nil
                let fontSize = messageFontSize(primary: isPrimaryMsg)
                let maxLines: Int
                if isExpanded {
                    maxLines = hasAttachment ? 3 : 6
                } else if visibleMessages.count == 1 {
                    maxLines = bodyMaxLines
                } else if isPrimaryMsg {
                    maxLines = max(2, bodyMaxLines - 2)
                } else {
                    maxLines = 2
                }

                let hasBodyOrSender = !displayBody.isEmpty || msg.hasBodyAnnotation || !(msg.sender ?? "").isEmpty
                if hasBodyOrSender || !hasAttachment {
                    let msgLabel = reusable.removeValue(forKey: msg.id) ?? BitmapTextField(wrappingLabelWithString: "")
                    let labelLines = hasAttachment ? min(maxLines, 2) : maxLines
                    msgLabel.attributedStringValue = formatMessageAttributedString(
                        message: msg,
                        displayBody: displayBody,
                        fontSize: fontSize,
                        isPrimary: isPrimaryMsg,
                        isBotCard: prio == .bot,
                        showTimeCue: visibleMessages.count > 1,
                        maxLines: labelLines
                    )
                    messageFields.append(MessageField(
                        label: msgLabel, id: msg.id, timeCue: visibleMessages.count > 1 ? msg.deliveredDate : nil
                    ))
                    msgLabel.usesSingleLineMode = false
                    msgLabel.lineBreakMode = .byTruncatingTail
                    msgLabel.maximumNumberOfLines = labelLines
                    msgLabel.isSelectable = false
                    msgLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

                    if msg.repeatCount > 1 {
                        msgLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                        let repeatPill = makePill(
                            text: "×\(msg.repeatCount)",
                            background: BoardColors.textWhite(alpha: 0.16),
                            textColor: BoardColors.textWhite(alpha: highContrast ? 0.96 : 0.88)
                        )
                        let msgRow = NSStackView(views: [msgLabel, repeatPill])
                        msgRow.orientation = .horizontal
                        msgRow.alignment = .top
                        msgRow.spacing = 6
                        messageViews.append(msgRow)
                    } else {
                        messageViews.append(msgLabel)
                    }
                }

                if let previewImage {
                    messageViews.append(makePreviewView(image: previewImage, isPrimary: isPrimaryMsg))
                }
                if let richAttachment {
                    messageViews.append(
                        makeAttachmentView(
                            attachment: richAttachment,
                            isPrimary: isPrimaryMsg,
                            messageCount: visibleMessages.count
                        )
                    )
                }
            }
            if visiblePreviewIDs.count != messagePreviewCache.count {
                messagePreviewCache = messagePreviewCache.filter { visiblePreviewIDs.contains($0.key) }
            }
        }

        var expandedScrollView: NSScrollView?
        if isExpanded && !privacyModeEnabled && !messageViews.isEmpty {
            let msgStack = NSStackView(views: messageViews)
            msgStack.translatesAutoresizingMaskIntoConstraints = false
            msgStack.orientation = .vertical
            msgStack.alignment = .leading
            msgStack.spacing = scale.stackSpacing

            let docContainer = FlippedView(frame: .zero)
            docContainer.translatesAutoresizingMaskIntoConstraints = false
            docContainer.addSubview(msgStack)

            let scrollView = NSScrollView()
            scrollView.translatesAutoresizingMaskIntoConstraints = false
            scrollView.drawsBackground = false
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.borderType = .noBorder
            scrollView.documentView = docContainer
            scrollView.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
            scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            let minHeightConstraint = scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 60)
            minHeightConstraint.priority = .defaultHigh
            minHeightConstraint.isActive = true

            NSLayoutConstraint.activate([
                msgStack.leadingAnchor.constraint(equalTo: docContainer.leadingAnchor),
                msgStack.trailingAnchor.constraint(equalTo: docContainer.trailingAnchor),
                msgStack.topAnchor.constraint(equalTo: docContainer.topAnchor),
                msgStack.bottomAnchor.constraint(equalTo: docContainer.bottomAnchor),

                docContainer.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
                docContainer.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
                docContainer.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
                docContainer.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            ])
            for subview in messageViews {
                subview.widthAnchor.constraint(equalTo: msgStack.widthAnchor).isActive = true
            }
            expandedScrollView = scrollView
            expandedScrollViewRef = scrollView
            verticalViews.append(scrollView)
        } else {
            verticalViews.append(contentsOf: messageViews)
        }

        let mainStack = NSStackView(views: verticalViews)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.detachesHiddenViews = true
        mainStack.spacing = scale.stackSpacing
        mainStack.wantsLayer = true
        self.mainStackView = mainStack
        foreground.addSubview(mainStack)
        applyVisualDecay(now: nowProvider())

        let isCompactScale = (scale == .compact || isDense)
        let btnScale = CGFloat(max(0.88, min(1.25, fontMultiplier)))
        let btnHeight: CGFloat = ceil((isCompactScale ? 22 : 26) * btnScale)
        let btnFontSize: CGFloat = round((isCompactScale ? 10.5 : 11.5) * btnScale * 2.0) / 2.0
        let btnPad: CGFloat = ceil((isCompactScale ? 8 : 10) * btnScale)
        let btnIconSize: CGFloat = round((isCompactScale ? 10.5 : 11.5) * btnScale * 2.0) / 2.0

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
            toolTip: card.messages.first?.attachment?.validLinkURL != nil ? "첨부 링크 복사" : "최신 메시지 복사",
            onTap: { [weak self] in
                self?.copyLatestPayload()
            }
        )
        copyButton.isEnabled = !privacyModeEnabled
        copyButton.canPerformAction = { [weak self] in self?.canCopyContent == true }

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
            leadingSymbol: card.isPinned ? "pin.fill" : "pin",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: card.isPinned ? 0.28 : 0.14,
            hoverAlpha: 0.36,
            borderAlpha: card.isPinned ? 0.55 : 0.24,
            toolTip: card.isPinned ? "상단 고정 해제" : "상단에 고정 (모두 지우기·자동 정리에서 보호)",
            onTap: { [weak self] in
                guard let self else { return }
                self.pinButton.triggerSymbolBounce(reduceMotion: MotionPolicy.shouldReduceMotion(input: self.motionInputProvider()))
                self.onTogglePin()
            }
        )

        let isNarrowCard = frame.width < 360
        muteButton = PillActionButton(
            title: isNarrowCard ? nil : (isCompactScale ? "숨김" : "숨기기"),
            leadingSymbol: "bell.slash.fill",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isNarrowCard ? 7 : btnPad,
            cornerRadius: 8,
            baseAlpha: 0.16,
            hoverAlpha: 0.28,
            borderAlpha: 0.28,
            toolTip: card.isThread ? "이 글타래 알림 숨기기" : "이 대화방 알림 숨기기"
        )
        muteButton.isEnabled = roomRuleSelection != nil
        muteButton.canPerformAction = { [weak self] in
            guard let self else { return false }
            return self.validatedRoomRuleTarget(self.roomRuleSelection) != nil
        }
        muteButton.performValidatedTap = { [weak self] in
            guard let self else { return false }
            return self.performRoomMute(self.roomRuleSelection)
        }
        muteButton.makePointerTap = { [weak self] in
            let selection = self?.roomRuleSelection
            return { [weak self] _ in _ = self?.performRoomMute(selection) }
        }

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
            let openHint = NSTextField(labelWithString: "")
            openHintLabel = openHint
            refreshOpenActionHint()
            openHint.font = NSFont.systemFont(ofSize: round(11 * CGFloat(fontMultiplier)), weight: .regular)
            openHint.textColor = BoardColors.textWhite(alpha: highContrast ? 0.88 : 0.72)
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
        let idleAlpha: CGFloat = motionInputProvider().increaseContrast ? 0.78 : 0.42
        actionRow.alphaValue = isHovered ? 1.0 : idleAlpha
        self.actionRowView = actionRow
        foreground.addSubview(actionRow)

        let bottomPad = max(10, pad - 6)
        let mainBottomConstraint = expandedScrollView != nil
            ? mainStack.bottomAnchor.constraint(equalTo: actionRow.topAnchor, constant: -8)
            : mainStack.bottomAnchor.constraint(lessThanOrEqualTo: actionRow.topAnchor, constant: -8)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: foreground.leadingAnchor, constant: pad),
            mainStack.trailingAnchor.constraint(equalTo: foreground.trailingAnchor, constant: -pad),
            mainStack.topAnchor.constraint(equalTo: foreground.topAnchor, constant: pad),
            mainBottomConstraint,
            topRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),

            actionRow.leadingAnchor.constraint(equalTo: foreground.leadingAnchor, constant: pad),
            actionRow.trailingAnchor.constraint(equalTo: foreground.trailingAnchor, constant: -pad),
            actionRow.bottomAnchor.constraint(equalTo: foreground.bottomAnchor, constant: -bottomPad),
        ])

        for subview in verticalViews where subview !== topRow && subview !== expandControl {
            subview.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }

        if let scrollView = expandedScrollView, let docView = scrollView.documentView {
            layoutSubtreeIfNeeded()
            let maxY = max(0, docView.bounds.height - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// Legibility floors follow the user's font scale so smaller settings never leave secondary text larger than primary text.
    private func scaledFontFloor(_ size: CGFloat) -> CGFloat {
        round(size * CGFloat(fontMultiplier) * 2) / 2
    }

    private func makeThreadTopicRow(topic: String, highContrast: Bool) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4

        if let sym = NSImage(systemSymbolName: "arrow.turn.down.right", accessibilityDescription: nil) {
            let iconCfg = NSImage.SymbolConfiguration(
                pointSize: round(9.5 * CGFloat(fontMultiplier)),
                weight: .semibold
            )
            let iv = NSImageView(image: sym.withSymbolConfiguration(iconCfg) ?? sym)
            iv.setAccessibilityElement(false)
            iv.contentTintColor = BoardColors.textWhite(alpha: highContrast ? 0.86 : 0.56)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(iv)
        }

        let topicFontSize = max(scaledFontFloor(10.5), scale.timeFontSize(multiplier: fontMultiplier, isDense: isDense) - 0.5)
        let label = NSTextField(labelWithString: topic)
        label.font = NSFont.systemFont(ofSize: topicFontSize, weight: .medium)
        label.textColor = BoardColors.textWhite(alpha: highContrast ? 0.90 : 0.68)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.isSelectable = false
        label.toolTip = topic
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)

        self.threadTopicLabel = label
        self.threadTopicRow = row
        return row
    }

    private func makePersistentSummaryStripView() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.masksToBounds = true
        let highContrast = motionInputProvider().increaseContrast
        container.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(highContrast ? 0.30 : 0.20).cgColor
        container.layer?.borderWidth = highContrast ? 1.2 : 0.9
        container.layer?.borderColor = NSColor.systemPurple.withAlphaComponent(highContrast ? 0.68 : 0.42).cgColor

        let accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(highContrast ? 0.95 : 0.85).cgColor
        container.addSubview(accentBar)

        let badgePill = NSView()
        badgePill.translatesAutoresizingMaskIntoConstraints = false
        badgePill.wantsLayer = true
        badgePill.layer?.cornerRadius = 5
        badgePill.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(highContrast ? 0.45 : 0.30).cgColor
        badgePill.setContentHuggingPriority(.required, for: .horizontal)
        badgePill.setContentCompressionResistancePriority(.required, for: .horizontal)

        let badgeLabel = NSTextField(labelWithString: "AI 요약")
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: round(10.5 * CGFloat(fontMultiplier)), weight: .bold)
        badgeLabel.textColor = BoardColors.textWhite(alpha: highContrast ? 1.0 : 0.95)
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.summaryBadgeLabel = badgeLabel
        self.summaryBadgePill = badgePill

        let badgeStack = NSStackView()
        badgeStack.translatesAutoresizingMaskIntoConstraints = false
        badgeStack.orientation = .horizontal
        badgeStack.alignment = .centerY
        badgeStack.spacing = 3
        badgeStack.setHuggingPriority(.required, for: .horizontal)
        badgeStack.setHuggingPriority(.required, for: .vertical)
        if let sparkImg = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil) {
            let iconCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
            let iv = NSImageView(image: sparkImg.withSymbolConfiguration(iconCfg) ?? sparkImg)
            iv.setAccessibilityElement(false)
            iv.contentTintColor = BoardColors.textWhite(alpha: highContrast ? 1.0 : 0.95)
            iv.translatesAutoresizingMaskIntoConstraints = false
            badgeStack.addArrangedSubview(iv)
        }
        badgeStack.addArrangedSubview(badgeLabel)
        badgePill.addSubview(badgeStack)
        NSLayoutConstraint.activate([
            badgeStack.leadingAnchor.constraint(equalTo: badgePill.leadingAnchor, constant: 6),
            badgeStack.trailingAnchor.constraint(equalTo: badgePill.trailingAnchor, constant: -6),
            badgeStack.topAnchor.constraint(equalTo: badgePill.topAnchor, constant: 2),
            badgeStack.bottomAnchor.constraint(equalTo: badgePill.bottomAnchor, constant: -2),
        ])

        let tagPill = NSView()
        tagPill.translatesAutoresizingMaskIntoConstraints = false
        tagPill.wantsLayer = true
        tagPill.layer?.cornerRadius = 5
        tagPill.setContentHuggingPriority(.required, for: .horizontal)
        tagPill.setContentCompressionResistancePriority(.required, for: .horizontal)

        let tagLabel = NSTextField(labelWithString: "")
        tagLabel.translatesAutoresizingMaskIntoConstraints = false
        tagLabel.font = NSFont.systemFont(ofSize: round(10 * CGFloat(fontMultiplier)), weight: .semibold)
        tagLabel.setContentHuggingPriority(.required, for: .horizontal)
        tagLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        tagPill.addSubview(tagLabel)
        NSLayoutConstraint.activate([
            tagLabel.leadingAnchor.constraint(equalTo: tagPill.leadingAnchor, constant: 6),
            tagLabel.trailingAnchor.constraint(equalTo: tagPill.trailingAnchor, constant: -6),
            tagLabel.topAnchor.constraint(equalTo: tagPill.topAnchor, constant: 2),
            tagLabel.bottomAnchor.constraint(equalTo: tagPill.bottomAnchor, constant: -2),
        ])
        tagPill.isHidden = true
        self.summaryActionTagPill = tagPill
        self.summaryActionTagLabel = tagLabel

        let label = BitmapTextField(wrappingLabelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isSelectable = false
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.summaryLabel = label

        let row = NSStackView(views: [badgePill, tagPill, label])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        row.detachesHiddenViews = true
        container.addSubview(row)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: container.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            row.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        self.summaryStripContainer = container
        return container
    }

    private func syncSummaryShimmer(allowsAnimation: Bool) {
        guard let layer = summaryBadgePill?.layer else { return }
        guard allowsAnimation, !privacyModeEnabled, card.isSummarizing,
              (card.summaryText ?? "").isEmpty else {
            layer.removeAnimation(forKey: "summaryShimmer")
            return
        }
        guard layer.animation(forKey: "summaryShimmer") == nil else { return }
        let shimmer = CABasicAnimation(keyPath: "opacity")
        shimmer.fromValue = 0.55
        shimmer.toValue = 1.0
        shimmer.duration = 0.95
        shimmer.autoreverses = true
        shimmer.repeatCount = .infinity
        shimmer.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(shimmer, forKey: "summaryShimmer")
    }

    private func updateSummaryStripInPlace() {
        guard let container = summaryStripContainer,
              let label = summaryLabel else {
            return
        }
        if privacyModeEnabled {
            container.isHidden = true
            label.stringValue = ""
            label.toolTip = nil
            return
        }
        let summary = card.summaryText
        let actionTag = card.summaryActionTag
        let hasSummary = !(summary ?? "").isEmpty
        let shouldShow = !privacyModeEnabled && (hasSummary || card.isSummarizing)
        container.isHidden = !shouldShow

        let highContrast = motionInputProvider().increaseContrast
        let bodyFontSize = scale.bodyFontSize(multiplier: fontMultiplier, isDense: isDense)

        if hasSummary, let summary {
            label.stringValue = summary
            label.font = NSFont.systemFont(ofSize: max(12.0, bodyFontSize - 2.0), weight: .medium)
            label.textColor = BoardColors.textWhite(alpha: highContrast ? 1.0 : 0.94)
            label.maximumNumberOfLines = 2
            label.usesSingleLineMode = false
            label.lineBreakMode = .byTruncatingTail
            let tagPrefix = actionTag.map { "[\($0)] " } ?? ""
            label.toolTip = "AI 요약: \(tagPrefix)\(summary)"
            label.setAccessibilityLabel("AI 요약: \(tagPrefix)\(summary)")
        } else if card.isSummarizing {
            label.stringValue = "요약 생성 중…"
            label.font = NSFont.systemFont(ofSize: max(11.5, bodyFontSize - 2.5), weight: .medium)
            label.textColor = BoardColors.textWhite(alpha: highContrast ? 0.85 : 0.65)
            label.maximumNumberOfLines = 1
            label.usesSingleLineMode = true
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityLabel("AI 요약 생성 중")
        } else {
            label.stringValue = ""
        }

        if let tagPill = summaryActionTagPill, let tagLabel = summaryActionTagLabel {
            if hasSummary, let actionTag, !actionTag.isEmpty {
                let isUrgentTag = actionTag.contains("장애") || actionTag.contains("승인") || actionTag.contains("답장")
                let tagColor: NSColor = isUrgentTag ? .systemOrange : .systemTeal
                tagPill.layer?.backgroundColor = tagColor.withAlphaComponent(highContrast ? 0.36 : 0.24).cgColor
                tagLabel.stringValue = actionTag
                tagLabel.textColor = tagColor.blended(withFraction: 0.45, of: .white) ?? .white
                tagPill.isHidden = false
            } else {
                tagLabel.stringValue = ""
                tagPill.isHidden = true
            }
        }
    }

    private func messagePreviewImage(for messageID: UUID, data: Data) -> NSImage? {
        if let cached = messagePreviewCache[messageID], cached.data == data {
            return cached.image
        }
        let image = NSImage(data: data).flatMap {
            $0.size.width > 0 && $0.size.height > 0 ? $0 : nil
        }
        messagePreviewCache[messageID] = CachedMessagePreview(data: data, image: image)
        return image
    }

    private func makePreviewView(image: NSImage, isPrimary: Bool) -> NSView {
        let maxHeight: CGFloat = switch scale {
        case .hero: 140
        case .large: 108
        case .medium: 84
        case .compact: 66
        }
        let height = min(image.size.height, isPrimary ? maxHeight : min(maxHeight, 44))
        let preview = BoardMediaPreviewView(image: image)
        preview.animates = allowsAnimations(motionInput: motionInputProvider())
        mediaViews.append(preview)
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.imageScaling = .scaleProportionallyDown
        preview.imageAlignment = .alignLeft

        let preferredHeight = preview.heightAnchor.constraint(equalToConstant: height)
        // Keep the preview flexible in short cards, after reserving space for the text and actions.
        preferredHeight.priority = NSLayoutConstraint.Priority(isPrimary ? 249 : 248)
        NSLayoutConstraint.activate([
            preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 0),
            preview.heightAnchor.constraint(lessThanOrEqualToConstant: height),
            preview.heightAnchor.constraint(
                lessThanOrEqualTo: preview.widthAnchor,
                multiplier: image.size.height / image.size.width
            ),
            preferredHeight,
        ])
        return preview
    }

    private func makeAttachmentView(
        attachment: NotificationAttachment,
        isPrimary: Bool,
        messageCount: Int
    ) -> NSView {
        let container = ClickableAttachmentBox(isPrimary: isPrimary)

        let accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = BoardColors.doorayAccent(from: attachment.colorHex).cgColor
        container.addSubview(accentBar)

        let metrics = scale.attachmentMetrics(
            isPrimary: isPrimary,
            messageCount: messageCount,
            multiplier: fontMultiplier,
            isDense: isDense
        )
        let linkURL = attachment.validLinkURL
        let titleBaseColor = BoardColors.attachmentTitle(isPrimary: isPrimary)
        let titleFont = NSFont.systemFont(ofSize: metrics.titleSize, weight: .semibold)
        let highContrast = motionInputProvider().increaseContrast

        var innerViews: [NSView] = []
        var titleRowViews: [NSView] = []
        if let title = attachment.title, !title.isEmpty {
            let displayTitle = linkURL != nil ? "\(title) ↗" : title
            let titleLbl = BitmapTextField(wrappingLabelWithString: "")
            // In single-line mode the field's own font sets the baseline.
            titleLbl.font = titleFont
            titleLbl.attributedStringValue = mentionBuilder.attributedString(
                text: displayTitle,
                baseFont: titleFont,
                baseColor: titleBaseColor
            )
            titleLbl.usesSingleLineMode = (scale != .hero && scale != .large)
            titleLbl.lineBreakMode = .byTruncatingTail
            titleLbl.maximumNumberOfLines = (scale == .hero || scale == .large) ? 2 : 1
            titleLbl.isSelectable = false
            titleLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleRowViews.append(titleLbl)
        } else if linkURL != nil || attachment.extraCount > 0 {
            let labelStr = linkURL != nil ? "링크 열기 ↗" : "첨부"
            let linkLbl = NSTextField(labelWithString: labelStr)
            linkLbl.font = titleFont
            linkLbl.textColor = titleBaseColor
            linkLbl.lineBreakMode = .byTruncatingTail
            linkLbl.maximumNumberOfLines = 1
            linkLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            linkLbl.isSelectable = false
            titleRowViews.append(linkLbl)
        }
        if let host = linkURL?.host, !host.isEmpty {
            let hostLbl = NSTextField(labelWithString: host)
            hostLbl.font = NSFont.systemFont(ofSize: max(scaledFontFloor(10), metrics.textSize - 1), weight: .regular)
            hostLbl.textColor = BoardColors.textWhite(alpha: highContrast ? 0.88 : 0.65)
            hostLbl.lineBreakMode = .byTruncatingMiddle
            hostLbl.maximumNumberOfLines = 1
            hostLbl.setContentHuggingPriority(.required, for: .horizontal)
            hostLbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            titleRowViews.append(hostLbl)
        }
        if attachment.extraCount > 0 {
            let extraPill = makePill(
                text: "+\(attachment.extraCount)",
                background: BoardColors.textWhite(alpha: isPrimary ? 0.18 : 0.12),
                textColor: titleBaseColor
            )
            titleRowViews.append(extraPill)
        }
        if titleRowViews.count == 1 {
            innerViews.append(titleRowViews[0])
        } else if !titleRowViews.isEmpty {
            let titleRow = NSStackView(views: titleRowViews)
            titleRow.orientation = .horizontal
            titleRow.alignment = .centerY
            titleRow.spacing = 6
            innerViews.append(titleRow)
        }

        if let text = attachment.text, !text.isEmpty {
            let textLbl = BitmapTextField(wrappingLabelWithString: "")
            textLbl.attributedStringValue = mentionBuilder.attributedString(
                text: text,
                baseFont: NSFont.systemFont(ofSize: metrics.textSize, weight: .regular),
                baseColor: BoardColors.textWhite(alpha: isPrimary ? (highContrast ? 0.96 : 0.88) : (highContrast ? 0.85 : 0.68))
            )
            textLbl.usesSingleLineMode = false
            textLbl.lineBreakMode = .byTruncatingTail
            textLbl.maximumNumberOfLines = metrics.textMaxLines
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
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: metrics.verticalPadding),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -metrics.verticalPadding),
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
            clickableAttachmentBoxes.append(container)
        }

        return container
    }

    private func makePillWithLabel(
        symbolName: String? = nil,
        text: String,
        background: NSColor,
        textColor: NSColor
    ) -> (container: NSView, label: NSTextField) {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = background.cgColor
        container.layer?.cornerRadius = 6

        let lbl = NSTextField(labelWithString: text)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = NSFont.systemFont(ofSize: round(10 * CGFloat(fontMultiplier)), weight: .bold)
        lbl.textColor = textColor
        lbl.setContentHuggingPriority(.required, for: .horizontal)
        lbl.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        // Content hugging has no effect on a plain container; the stack inside it has to refuse to grow.
        stack.setHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.required, for: .vertical)
        if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: round(9.5 * CGFloat(fontMultiplier)), weight: .bold)
            let iv = NSImageView(image: img.withSymbolConfiguration(cfg) ?? img)
            iv.setAccessibilityElement(false)
            iv.contentTintColor = textColor
            iv.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(iv)
        }
        stack.addArrangedSubview(lbl)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        container.setContentHuggingPriority(.required, for: .horizontal)
        container.setContentCompressionResistancePriority(.required, for: .horizontal)
        return (container, lbl)
    }

    private func makePill(text: String, background: NSColor, textColor: NSColor) -> NSView {
        makePillWithLabel(symbolName: nil, text: text, background: background, textColor: textColor).container
    }

    private func formatMessageAttributedString(
        message: DoorayNotification,
        displayBody: String,
        fontSize: CGFloat,
        isPrimary: Bool,
        isBotCard: Bool,
        showTimeCue: Bool = false,
        maxLines: Int
    ) -> NSAttributedString {
        let highContrast = motionInputProvider().increaseContrast
        let key = MessageTextCacheKey(
            messageId: message.id,
            deliveredDate: message.deliveredDate,
            fontSizeKey: Int(round(fontSize * 10)),
            isPrimary: isPrimary,
            isBotCard: isBotCard,
            showTimeCue: showTimeCue,
            priority: message.priority,
            sender: message.sender ?? "",
            displayBody: displayBody,
            revision: message.revision,
            forwardedFrom: message.forwardedFrom,
            isSingleLine: maxLines == 1,
            highContrast: highContrast,
            timeZoneIdentifier: calendar.timeZone.identifier
        )
        if let cached = formattedMessageCache[key] {
            return cached
        }
        let result = NSMutableAttributedString()
        let baseAlpha: CGFloat = isBotCard ? (isPrimary ? 0.78 : 0.62) : (isPrimary ? 0.94 : 0.72)
        let bodyColor = BoardColors.textWhite(alpha: baseAlpha)

        if showTimeCue {
            let cueAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: max(scaledFontFloor(10), fontSize - 2), weight: .regular),
                .foregroundColor: BoardColors.textWhite(alpha: isPrimary ? 0.56 : 0.45),
            ]
            result.append(NSAttributedString(string: "\(BoardFormatters.formatTime(message.deliveredDate, calendar: calendar))  ", attributes: cueAttr))
        }

        if let sender = message.sender, !sender.isEmpty {
            let senderColor = BoardColors.senderColor(priority: message.priority, isPrimary: isPrimary)
            let senderAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: senderColor,
            ]
            let senderText = displayBody.isEmpty && !message.hasBodyAnnotation ? sender : "\(sender)  "
            result.append(NSAttributedString(string: senderText, attributes: senderAttr))
        }

        if !displayBody.isEmpty || message.hasBodyAnnotation {
            result.append(
                mentionBuilder.messageBody(
                    message, body: displayBody, layout: maxLines == 1 ? .singleLine : .limited,
                    baseFont: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                    baseColor: bodyColor, highContrast: highContrast
                )
            )
            if maxLines != 1 { MentionAttributedTextBuilder.truncatingFirstLine(in: result, of: message) }
        }
        if formattedMessageCache.count > 120 {
            formattedMessageCache.removeAll()
        }
        formattedMessageCache[key] = result
        return result
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea)
        if isHovered != inside {
            isHovered = inside
        }
    }

    public func syncHoverFromCursor() {
        let inside = isCursorInsideVisibleRect()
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
        bodyPress = nil
        swipeGesture = nil
        applySwipeVisualOffset(0, animated: false)
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override public func isAccessibilityElement() -> Bool { true }

    override public func accessibilityPerformPress() -> Bool {
        onActivate(false)
        return true
    }

    override public func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let opening = roomOpening
        var actions: [NSAccessibilityCustomAction] = [
            NSAccessibilityCustomAction(name: openActionTitle(for: opening)) { [weak self] in
                guard let self, opening.matches(self.roomOpening) else { return false }
                self.onActivate(false)
                return true
            },
            NSAccessibilityCustomAction(name: card.isPinned ? "상단 고정 해제" : "상단 고정") { [weak self] in
                self?.onTogglePin()
                return true
            },
        ]
        if onSnooze != nil {
            actions.append(
                NSAccessibilityCustomAction(name: "30분 뒤 다시 알림") { [weak self] in
                    self?.onSnooze?(.after(SwipeTriagePolicy.defaultSnoozeDuration))
                    return true
                }
            )
        }
        if expandButton != nil {
            actions.append(
                NSAccessibilityCustomAction(name: isExpanded ? "메시지 접기" : "전체 메시지 펼치기") { [weak self] in
                    self?.toggleExpanded()
                    return true
                }
            )
        }
        let selection = roomRuleSelection
        if onToggleVIP != nil, let selection, let item = card.messages.first {
            let actionTitle = VIPActionLabel.title(for: item, settings: roomRuleSettings())
            actions.append(
                NSAccessibilityCustomAction(name: actionTitle) { [weak self] in
                    guard let self else { return false }
                    return self.toggleContextualVIP(selection, label: actionTitle)
                }
            )
        }
        if canCopyContent {
            actions.append(
                NSAccessibilityCustomAction(name: "메시지 복사") { [weak self] in
                    guard let self, self.canCopyContent else { return false }
                    self.contextCopyPayload()
                    return true
                }
            )
        }
        if let selection {
            actions.append(
                NSAccessibilityCustomAction(name: RoomRuleSelection.muteTitle(isThread: card.isThread)) { [weak self] in
                    self?.performRoomMute(selection) == true
                }
            )
        }
        actions.append(
            NSAccessibilityCustomAction(name: "확인 처리") { [weak self] in
                self?.onDismiss()
                return true
            }
        )
        return actions
    }

    private func isInteractiveSubviewPoint(_ pt: NSPoint) -> Bool {
        let copyRect = convert(copyButton.bounds, from: copyButton)
        let snoozeRect = convert(snoozeButton.bounds, from: snoozeButton)
        let pinRect = convert(pinButton.bounds, from: pinButton)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        let muteRect = convert(muteButton.bounds, from: muteButton)
        return copyRect.contains(pt)
            || (!snoozeButton.isHidden && snoozeRect.contains(pt))
            || pinRect.contains(pt)
            || closeRect.contains(pt)
            || muteRect.contains(pt)
            || (expandButton.map { convert($0.bounds, from: $0).contains(pt) } ?? false)
            || clickableAttachmentBoxes.contains(where: { !$0.isHidden && convert($0.bounds, from: $0).contains(pt) })
    }

    override public func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), !isInteractiveSubviewPoint(pt) else { return }
        bodyPress = (event.locationInWindow, roomOpening)
        if !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            mainStackView?.alphaValue = currentDecayAlpha * 0.88
        }
    }

    override public func mouseDragged(with event: NSEvent) {
        guard let bodyPress, movedBeyondClickSlop(from: bodyPress.origin, to: event.locationInWindow) else { return }
        self.bodyPress = nil
        applyVisualDecay(now: nowProvider())
    }

    override public func mouseUp(with event: NSEvent) {
        guard let bodyPress else { return }
        self.bodyPress = nil
        applyVisualDecay(now: nowProvider())
        let location = event.locationInWindow
        let pt = convert(location, from: nil)
        let optionPressed = event.modifierFlags.contains(.option)
        guard !movedBeyondClickSlop(from: bodyPress.origin, to: location), bounds.contains(pt),
              !isInteractiveSubviewPoint(pt), bodyPress.opening.matches(roomOpening, optionPressed: optionPressed) else { return }
        onActivate(optionPressed)
    }

    private func movedBeyondClickSlop(from origin: NSPoint, to point: NSPoint) -> Bool {
        max(abs(point.x - origin.x), abs(point.y - origin.y)) >= 5
    }

    override public func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else {
            super.scrollWheel(with: event)
            return
        }

        let phase = event.phase
        switch phase {
        case .began:
            if swipeGesture?.isHorizontal == true { applySwipeVisualOffset(0, animated: false) }
            swipeGesture = SwipeGesture()
        case .changed, .ended:
            break
        case .cancelled:
            let wasHorizontal = swipeGesture?.isHorizontal == true
            swipeGesture = nil
            if wasHorizontal {
                applySwipeVisualOffset(0, animated: true)
            } else {
                super.scrollWheel(with: event)
            }
            return
        default:
            super.scrollWheel(with: event)
            return
        }

        guard var gesture = swipeGesture else {
            super.scrollWheel(with: event)
            return
        }
        gesture.delta.x += event.scrollingDeltaX
        gesture.delta.y += event.scrollingDeltaY
        if gesture.isHorizontal == nil, abs(gesture.delta.x) + abs(gesture.delta.y) > 6 {
            gesture.isHorizontal = abs(gesture.delta.x) > abs(gesture.delta.y)
        }
        swipeGesture = phase == .ended ? nil : gesture

        guard gesture.isHorizontal == true else {
            super.scrollWheel(with: event)
            return
        }

        if phase == .ended || !gesture.thresholdHapticFired {
            let action = SwipeTriagePolicy.evaluate(
                accumulatedDeltaX: Double(gesture.delta.x),
                accumulatedDeltaY: Double(gesture.delta.y),
                allowSnooze: onSnooze != nil
            )
            if phase == .ended {
                applySwipeVisualOffset(0, animated: true)
                dispatchSwipeAction(action)
                return
            }
            if action != .none {
                swipeGesture?.thresholdHapticFired = true
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
            }
        }
        let offset = SwipeTriagePolicy.clampedVisualOffset(for: Double(gesture.delta.x), maxOffset: 76.0)
        applySwipeVisualOffset(CGFloat(offset), animated: false)
    }

    private func applySwipeVisualOffset(_ offset: CGFloat, animated: Bool = false) {
        swipeVisualGeneration &+= 1
        let generation = swipeVisualGeneration
        swipeUnderlayView?.layer?.removeAnimation(forKey: "swipeHintFade")
        let reduceMotion = MotionPolicy.shouldReduceMotion(input: motionInputProvider())
        let targetView = cardForegroundView ?? mainStackView
        if offset == 0 {
            if animated && !reduceMotion && window?.isVisible == true, let targetView {
                let startTx = targetView.layer?.presentation()?.affineTransform().tx
                    ?? targetView.layer?.affineTransform().tx
                    ?? 0
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                targetView.layer?.removeAnimation(forKey: "swipeSnap")
                targetView.layer?.setAffineTransform(.identity)
                CATransaction.commit()

                if abs(startTx) > 0.5 {
                    let spring = CASpringAnimation(keyPath: "transform.translation.x")
                    spring.fromValue = startTx
                    spring.toValue = 0
                    spring.mass = 1.0
                    spring.stiffness = 380
                    spring.damping = 26
                    spring.initialVelocity = 0
                    spring.duration = spring.settlingDuration
                    spring.isRemovedOnCompletion = true
                    targetView.layer?.add(spring, forKey: "swipeSnap")
                }

                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1.0
                fade.toValue = 0.0
                fade.duration = 0.18
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                CATransaction.begin()
                CATransaction.setCompletionBlock { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.swipeVisualGeneration == generation else { return }
                        self.swipeUnderlayView?.isHidden = true
                    }
                }
                swipeUnderlayView?.layer?.add(fade, forKey: "swipeHintFade")
                CATransaction.commit()
            } else {
                targetView?.layer?.removeAnimation(forKey: "swipeSnap")
                targetView?.layer?.setAffineTransform(.identity)
                swipeUnderlayView?.isHidden = true
                swipeDismissLabel?.alphaValue = 0
                swipeSnoozeLabel?.alphaValue = 0
            }
            return
        }

        let ratio = min(1.0, abs(offset) / 28.0)
        swipeUnderlayView?.isHidden = false
        if offset > 0 {
            swipeUnderlayView?.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.18 * ratio).cgColor
            swipeDismissLabel?.alphaValue = ratio
            swipeSnoozeLabel?.alphaValue = 0
        } else if onSnooze != nil {
            swipeUnderlayView?.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.18 * ratio).cgColor
            swipeDismissLabel?.alphaValue = 0
            swipeSnoozeLabel?.alphaValue = ratio
        } else {
            swipeUnderlayView?.isHidden = true
        }

        guard !reduceMotion else {
            targetView?.layer?.setAffineTransform(.identity)
            return
        }
        targetView?.layer?.setAffineTransform(CGAffineTransform(translationX: offset, y: 0))
    }

    private func dispatchSwipeAction(_ action: SwipeTriageAction) {
        switch action {
        case .none:
            break
        case .dismiss:
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
            onDismiss()
        case .snooze(let duration):
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
            onSnooze?(.after(duration))
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        let opening = roomOpening
        let openItem = NSMenuItem(
            title: openActionTitle(for: opening),
            action: #selector(contextOpenCard(_:)),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.representedObject = opening
        menu.addItem(openItem)

        let canCopy = canCopyContent
        func addCopyItem(_ title: String, action: Selector) {
            let item = NSMenuItem(title: title, action: canCopy ? action : nil, keyEquivalent: "")
            item.target = self
            item.isEnabled = canCopy
            menu.addItem(item)
        }

        addCopyItem("메시지 복사", action: #selector(contextCopyPayload))
        addCopyItem("전체 대화 복사", action: #selector(contextCopyFullConversation))
        if card.messages.contains(where: { $0.attachment?.validLinkURL != nil }) {
            addCopyItem("첨부 링크 복사", action: #selector(contextCopyAttachmentLink))
        }
        if let summary = card.summaryText, !summary.isEmpty {
            addCopyItem("AI 요약 복사", action: #selector(contextCopySummary))
        }

        let selection = roomRuleSelection
        if onToggleVIP != nil, let selection, let item = card.messages.first {
            let vipItem = NSMenuItem(
                title: VIPActionLabel.title(for: item, settings: roomRuleSettings()),
                action: #selector(contextToggleVIP(_:)),
                keyEquivalent: ""
            )
            vipItem.target = self
            vipItem.representedObject = selection
            menu.addItem(vipItem)
        }

        if expandButton != nil {
            let expandItem = NSMenuItem(
                title: isExpanded ? "메시지 접기" : "전체 메시지 펼치기",
                action: #selector(contextToggleExpand),
                keyEquivalent: ""
            )
            expandItem.target = self
            menu.addItem(expandItem)
        }

        let pinItem = NSMenuItem(
            title: card.isPinned ? "상단 고정 해제" : "상단 고정",
            action: #selector(contextTogglePin),
            keyEquivalent: ""
        )
        pinItem.target = self
        menu.addItem(pinItem)

        if onSnooze != nil {
            let snoozeRoot = NSMenuItem(title: "나중에 다시 보기", action: nil, keyEquivalent: "")
            snoozeRoot.submenu = buildSnoozeMenu()
            menu.addItem(snoozeRoot)
        }

        if let selection {
            let muteItem = NSMenuItem(
                title: RoomRuleSelection.muteTitle(isThread: card.isThread),
                action: #selector(contextMuteChannel(_:)),
                keyEquivalent: ""
            )
            muteItem.target = self
            muteItem.representedObject = selection
            menu.addItem(muteItem)
        }

        if let selection, onMuteTemporarily != nil {
            let muteRoot = NSMenuItem(
                title: RoomRuleSelection.muteTitle(isThread: card.isThread, temporarily: true),
                action: nil,
                keyEquivalent: ""
            )
            let muteSub = NSMenu()
            let mute1h = NSMenuItem(title: "1시간 동안 알림 끄기", action: #selector(contextMute1Hour(_:)), keyEquivalent: "")
            mute1h.target = self
            mute1h.representedObject = selection
            muteSub.addItem(mute1h)

            let mute8h = NSMenuItem(title: "오늘 하루 알림 끄기 (8시간)", action: #selector(contextMuteToday(_:)), keyEquivalent: "")
            mute8h.target = self
            mute8h.representedObject = selection
            muteSub.addItem(mute8h)

            muteRoot.submenu = muteSub
            menu.addItem(muteRoot)
        }

        menu.addItem(.separator())

        let dismissItem = NSMenuItem(title: "확인 처리 (닫기)", action: #selector(contextDismissCard), keyEquivalent: "")
        dismissItem.target = self
        menu.addItem(dismissItem)
        return menu
    }

    @objc private func contextOpenCard(_ sender: NSMenuItem) {
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        guard let opening = sender.representedObject as? CardRoomOpening,
              opening.matches(roomOpening, optionPressed: optionPressed) else { return }
        onActivate(optionPressed)
    }

    @objc private func contextCopyPayload() {
        copyLatestPayload(preferAttachmentLink: false)
    }

    @objc private func contextCopyFullConversation() {
        guard canCopyContent else { return }
        let text = MessageCopy.conversation(card.retainedMessagesChronologically, title: card.title, calendar: calendar)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc private func contextCopyAttachmentLink() {
        guard canCopyContent, let url = card.messages.lazy.compactMap({ $0.attachment?.validLinkURL }).first else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.absoluteString, forType: .string)
    }

    @objc private func contextCopySummary() {
        guard canCopyContent, let summary = card.summaryText, !summary.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(summary, forType: .string)
    }

    @discardableResult
    private func toggleContextualVIP(_ selection: RoomRuleSelection, label: String) -> Bool {
        guard let toggle = onToggleVIP, let current = roomRuleItem,
              let target = selection.validatedTarget(for: current, using: resolveRoomRuleTarget),
              VIPActionLabel.title(for: current, settings: roomRuleSettings()) == label else { return false }
        toggle(target)
        return true
    }

    @objc private func contextToggleVIP(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? RoomRuleSelection else { return }
        toggleContextualVIP(selection, label: sender.title)
    }

    @objc private func contextToggleExpand() {
        guard expandButton != nil, !privacyModeEnabled else { return }
        toggleExpanded()
    }

    @objc private func contextTogglePin() {
        onTogglePin()
    }

    private func validatedRoomRuleTarget(_ selection: RoomRuleSelection?) -> RoomRuleTarget? {
        selection?.validatedTarget(for: roomRuleItem, using: resolveRoomRuleTarget)
    }

    @discardableResult
    private func performRoomMute(_ selection: RoomRuleSelection?) -> Bool {
        guard let target = validatedRoomRuleTarget(selection) else { return false }
        onMute(target)
        return true
    }

    @objc private func contextMuteChannel(_ sender: NSMenuItem) {
        performRoomMute(sender.representedObject as? RoomRuleSelection)
    }

    @objc private func contextMute1Hour(_ sender: NSMenuItem) {
        guard let target = validatedRoomRuleTarget(sender.representedObject as? RoomRuleSelection) else { return }
        onMuteTemporarily?(target, 3600)
    }

    @objc private func contextMuteToday(_ sender: NSMenuItem) {
        guard let target = validatedRoomRuleTarget(sender.representedObject as? RoomRuleSelection) else { return }
        onMuteTemporarily?(target, 8 * 3600)
    }

    @objc private func contextDismissCard() {
        onDismiss()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { trackingContextMenu?.cancelTracking() }
        super.viewWillMove(toWindow: newWindow)
    }

    override public func rightMouseDown(with event: NSEvent) {}

    override public func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        let menu = buildContextMenu()
        trackingContextMenu = menu
        menu.popUp(positioning: nil, at: pt, in: self)
        trackingContextMenu = nil
        syncHoverFromCursor()
    }

    public func performMuteForTesting() {
        _ = muteButton.accessibilityPerformPress()
    }

    public func performMuteTemporarilyForTesting(_ duration: TimeInterval) {
        guard let target = validatedRoomRuleTarget(roomRuleSelection) else { return }
        onMuteTemporarily?(target, duration)
    }

    public func performSnoozeForTesting(_ duration: TimeInterval) {
        onSnooze?(.after(duration))
    }
}

/// The notification text remains in the card's accessibility summary; this view is decorative.
@MainActor
final class BoardMediaPreviewView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func isAccessibilityElement() -> Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
