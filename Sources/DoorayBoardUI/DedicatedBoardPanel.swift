import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class DedicatedBoardPanel: NonActivatingOverlayPanel, NSWindowDelegate {
    private static let outerPadding: CGFloat = 16
    private static let cardGap: CGFloat = 12

    private var snapshot: BoardSnapshot = BoardSnapshot()
    private var settings: SettingsSnapshot
    private let presenter: any BoardPresenterProtocol
    private let mentionMatcher: any MentionRangeMatching
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let snoozeOptionsProvider: @MainActor () -> [(title: String, duration: TimeInterval)]
    private let displaysProvider: @MainActor () -> [DisplayDescriptor]
    private let nowProvider: () -> Date
    private let calendar: Calendar

    private let clockTimer = MainActorTimerBox()
    private var cardViews: [BoardCardView] = []
    private weak var activeScrollView: NSScrollView?
    private var savedScrollY: CGFloat = 0
    private var expandedCardIds: Set<UUID> = []
    private var isDisplaySleeping = false
    private var isHeaderHovered = false

    private let backdropTintView = NSView()
    private let ambientP1EdgeView = NSView()
    private let headerView: BoardHeaderView
    private let canvasContainer = NSView()

    private weak var standbyView: BoardStandbyView?
    private weak var botTickerView: BotTickerBarView?

    private var highlightedCardId: UUID?
    private var pulseHighPriority: Bool = false

    public var onCardActivate: ((UUID, Bool) -> Void)?
    public var onCardDismiss: ((UUID) -> Void)?
    public var onChannelMute: ((String) -> Void)?
    public var onCardTogglePin: ((UUID) -> Void)?
    public var onCardSnooze: ((UUID, TimeInterval) -> Void)?
    public var onWakeSnoozedCard: ((UUID) -> Void)?
    public var onWakeAllSnoozed: (() -> Void)?
    public var onCardOpenLink: ((UUID, URL) -> Void)?
    public var onDismissBotCards: (() -> Void)?
    public var onHideBoard: (() -> Void)?
    public var onSelectDisplay: ((String, UInt32?) -> Void)?
    public var onPromptCustomDisplay: (() -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onOpenFullDiskAccess: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var onResetFilterToAll: (() -> Void)?
    public var onPauseStateTransition: (() -> Void)?
    public var onUndoDismissed: (() -> Void)?
    public var onClearAll: (() -> Void)?

    public init(
        frame: NSRect,
        settings: SettingsSnapshot = SettingsSnapshot(),
        presenter: any BoardPresenterProtocol = DefaultBoardPresenter(),
        mentionMatcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        snoozeOptionsProvider: (@MainActor () -> [(title: String, duration: TimeInterval)])? = nil,
        displaysProvider: (@MainActor () -> [DisplayDescriptor])? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let resolvedDisplaysProvider: @MainActor () -> [DisplayDescriptor] = displaysProvider ?? { ScreenBridge.descriptors() }
        self.settings = settings
        self.presenter = presenter
        self.mentionMatcher = mentionMatcher
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.snoozeOptionsProvider = snoozeOptionsProvider ?? { BoardFormatters.contextualSnoozeOptions(now: nowProvider(), calendar: calendar) }
        self.displaysProvider = resolvedDisplaysProvider
        self.nowProvider = nowProvider
        self.calendar = calendar

        let targetDisplayTitle = Self.resolvedDisplayTitle(settings: settings, displays: resolvedDisplaysProvider())
        self.headerView = BoardHeaderView(boardWidth: frame.width, targetDisplayTitle: targetDisplayTitle)

        super.init(contentRect: frame)

        self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        self.hasShadow = false
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false
        self.delegate = self

        buildShell(size: frame.size)
        wireHeaderCallbacks()
        syncClockTimerState()
        refreshAll(highlightedCardId: nil, pulseHighPriority: false)
    }

    deinit {
        clockTimer.invalidate()
    }

    override public func close() {
        delegate = nil
        clockTimer.invalidate()
        super.close()
    }

    // MARK: - Testing Inspection Helpers

    public var headerLeftFrameForTesting: NSRect { headerView.headerLeftFrame }
    public var headerRightFrameForTesting: NSRect { headerView.headerRightFrame }
    public var isClockTimerRunningForTesting: Bool { clockTimer.isRunning }
    public var botTickerFrameForTesting: NSRect? { botTickerView?.frame }
    public var cardViewsForTesting: [BoardCardView] { cardViews }
    public var standbyViewForTesting: BoardStandbyView? { standbyView }
    public var isAmbientP1EdgeVisibleForTesting: Bool { !ambientP1EdgeView.isHidden }
    public var isAmbientP1BreathingForTesting: Bool { ambientP1EdgeView.layer?.animation(forKey: "ambientBreathing") != nil }
    public var ambientP1EdgeColorForTesting: NSColor? {
        ambientP1EdgeView.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }
    }

    public func botTickerMenuForTesting(for botCards: [ChannelCard]) -> NSMenu {
        buildBotTickerMenu(for: botCards)
    }

    // MARK: - Public Lifecycle & Update API

    public func updateSharingType(hideFromScreenSharing: Bool) {
        settings.hideFromScreenSharing = hideFromScreenSharing
        sharingType = hideFromScreenSharing ? .none : .readOnly
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        syncClockTimerState()
        updateAmbientP1Edge()
    }

    public func windowDidChangeOcclusionState(_ notification: Notification) {
        syncClockTimerState()
        updateAmbientP1Edge()
    }

    public func updateBoardFrame(_ frame: NSRect) {
        guard self.frame != frame else { return }
        setFrame(frame, display: true)
        refreshHeaderControls()
        rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
    }

    public func update(
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        highlightedCardId: UUID? = nil,
        pulseHighPriority: Bool = false
    ) {
        self.snapshot = snapshot
        self.settings = settings
        self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        self.highlightedCardId = highlightedCardId
        self.pulseHighPriority = pulseHighPriority
        refreshAll(highlightedCardId: highlightedCardId, pulseHighPriority: pulseHighPriority)
    }

    public func updateWatcherStatus(_ status: WatcherStatus) {
        snapshot.watcherStatus = status
        refreshHeaderControls()
        if snapshot.cards.isEmpty {
            rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
        }
    }

    public func refreshHeaderControls() {
        let now = nowProvider()
        let title = Self.resolvedDisplayTitle(settings: settings, displays: displaysProvider())
        let undoTitle = snapshot.dismissedHistory.first?.title
        let recallTitle = undoTitle == nil ? snapshot.nextReplayableNotification?.title : nil
        headerView.update(
            cards: snapshot.cards,
            snoozedCards: snapshot.snoozedCards,
            watcherStatus: snapshot.watcherStatus,
            undoTitle: undoTitle,
            recallTitle: recallTitle,
            settings: settings,
            targetDisplayTitle: title,
            boardWidth: frame.width,
            now: now,
            calendar: calendar
        )
    }

    public func refreshPauseState(settings: SettingsSnapshot) {
        self.settings = settings
        refreshHeaderControls()
        if snapshot.cards.isEmpty {
            rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
        } else {
            updateBackdropForCurrentState()
        }
    }

    public func refreshClock() {
        updateClocks()
    }

    public func refreshAppearance(settings: SettingsSnapshot? = nil) {
        if let settings {
            self.settings = settings
            self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        }
        updateBackdropForCurrentState()
        rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
        updateAmbientP1Edge()
    }

    public func syncHeaderHoverFromCursor() {
        headerView.syncHoverFromCursor()
    }

    // MARK: - Private Shell & Timer Management

    private static func resolvedDisplayTitle(
        settings: SettingsSnapshot,
        displays: [DisplayDescriptor]
    ) -> String {
        settings.cliDisplayOverride
            ?? settings.targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
    }

    private func syncClockTimerState() {
        let shouldRun = !isDisplaySleeping && occlusionState.contains(.visible)
        if shouldRun {
            if !clockTimer.isRunning {
                startClockTimer()
            } else {
                updateClocks()
            }
        } else {
            clockTimer.invalidate()
        }
    }

    private func startClockTimer() {
        clockTimer.invalidate()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateClocks()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        clockTimer.set(timer)
        updateClockLabelsOnly()
    }

    private func updateClockLabelsOnly() {
        let now = nowProvider()
        let motionInput = motionInputProvider()
        let viewState = presenter.buildViewState(
            snapshot: snapshot,
            settings: settings,
            boardWidth: Double(frame.width),
            now: now,
            calendar: calendar,
            motionInput: motionInput
        )
        headerView.updateClock(now: now, calendar: calendar)
        standbyView?.updateClock(
            now: now,
            calendar: calendar,
            dailySummary: viewState.standbyDailySummary,
            isDimStandby: viewState.isDimStandby,
            pixelShiftOffset: viewState.pixelShiftOffset,
            motionInput: motionInput
        )
        for cardView in cardViews {
            cardView.updateRelativeTime(now: now, calendar: calendar)
        }
        updateBackdropForCurrentState()
    }

    private func updateClocks() {
        updateClockLabelsOnly()
        let now = nowProvider()
        let wasPaused = headerView.isPausedPillVisible
        let isNowPaused = settings.isEffectivelyPaused(at: now, calendar: calendar)
        if wasPaused != isNowPaused || settings.hasExpiredPauseTimer(at: now) {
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

        let motionInput = motionInputProvider()
        backdropTintView.frame = rootRect
        backdropTintView.autoresizingMask = [.width, .height]
        backdropTintView.wantsLayer = true
        backdropTintView.layer?.backgroundColor = BoardColors.backdrop(
            opacity: settings.backdropOpacity,
            reduceTransparency: motionInput.reduceTransparency
        ).cgColor
        effectView.addSubview(backdropTintView)

        headerView.onHoverChanged = { [weak self] inside in
            guard let self else { return }
            self.isHeaderHovered = inside
            let now = self.nowProvider()
            let dimStandby = self.snapshot.cards.isEmpty && (
                self.settings.dimStandbyMode
                    || self.settings.isQuietHoursActive(at: now, calendar: self.calendar)
                    || self.settings.isFocusSyncPauseActive(at: now)
            )
            let keepHeaderBright = !self.snapshot.snoozedCards.isEmpty || self.snapshot.watcherStatus.isPermissionDenied
            if dimStandby && !keepHeaderBright {
                let dimAlpha: CGFloat = self.motionInputProvider().increaseContrast ? 0.78 : 0.38
                self.headerView.alphaValue = inside ? 1.0 : dimAlpha
            } else {
                self.headerView.alphaValue = 1.0
            }
        }
        backdropTintView.addSubview(headerView)

        canvasContainer.translatesAutoresizingMaskIntoConstraints = false
        backdropTintView.addSubview(canvasContainer)

        ambientP1EdgeView.translatesAutoresizingMaskIntoConstraints = false
        ambientP1EdgeView.wantsLayer = true
        ambientP1EdgeView.isHidden = true
        backdropTintView.addSubview(ambientP1EdgeView)

        NSLayoutConstraint.activate([
            headerView.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: backdropTintView.topAnchor),

            canvasContainer.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            canvasContainer.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            canvasContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            canvasContainer.bottomAnchor.constraint(equalTo: backdropTintView.bottomAnchor),

            ambientP1EdgeView.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            ambientP1EdgeView.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            ambientP1EdgeView.topAnchor.constraint(equalTo: backdropTintView.topAnchor),
            ambientP1EdgeView.heightAnchor.constraint(equalToConstant: 3),
        ])

        self.contentView = effectView
    }

    private func updateAmbientP1Edge() {
        let hasMention = snapshot.cards.contains { $0.highestPriority == .mention }
        let hasDM = !hasMention && snapshot.cards.contains { $0.highestPriority == .dm }
        guard hasMention || hasDM else {
            ambientP1EdgeView.layer?.removeAnimation(forKey: "ambientBreathing")
            ambientP1EdgeView.isHidden = true
            return
        }
        let edgeColor: NSColor = hasMention ? .systemOrange : .systemBlue
        ambientP1EdgeView.layer?.backgroundColor = edgeColor.cgColor
        ambientP1EdgeView.isHidden = false

        let motionInput = motionInputProvider()
        let shouldAnimate = !MotionPolicy.shouldReduceMotion(input: motionInput)
            && !isDisplaySleeping
            && occlusionState.contains(.visible)
        if shouldAnimate {
            ambientP1EdgeView.alphaValue = 1.0
            if ambientP1EdgeView.layer?.animation(forKey: "ambientBreathing") == nil {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.45
                anim.toValue = 0.92
                anim.duration = 2.4
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ambientP1EdgeView.layer?.add(anim, forKey: "ambientBreathing")
            }
        } else {
            ambientP1EdgeView.layer?.removeAnimation(forKey: "ambientBreathing")
            ambientP1EdgeView.alphaValue = motionInput.increaseContrast ? 1.0 : 0.85
        }
    }

    private func wireHeaderCallbacks() {
        headerView.onHideBoard = { [weak self] in self?.onHideBoard?() }
        headerView.onDisplayButtonTapped = { [weak self] anchor in self?.showDisplayMenu(from: anchor) }
        headerView.onOpenSettingsMenu = { [weak self] anchor in self?.onOpenSettingsMenu?(anchor) }
        headerView.onOpenFullDiskAccess = { [weak self] in self?.onOpenFullDiskAccess?() }
        headerView.onTogglePause = { [weak self] in self?.onTogglePause?() }
        headerView.onResetFilterToAll = { [weak self] in self?.onResetFilterToAll?() }
        headerView.onUndoDismissed = { [weak self] in self?.onUndoDismissed?() }
        headerView.onClearAll = { [weak self] in self?.onClearAll?() }
        headerView.onWakeSnoozedCard = { [weak self] id in self?.onWakeSnoozedCard?(id) }
        headerView.onWakeAllSnoozed = { [weak self] in self?.onWakeAllSnoozed?() }
    }

    private func showDisplayMenu(from anchor: NSView) {
        let menu = NSMenu()
        let displays = displaysProvider()
        let activeName = Self.resolvedDisplayTitle(settings: settings, displays: displays)
        let activeDisplay = ScreenMatcher.resolveTargetDisplay(
            named: activeName,
            preferredDisplayId: settings.effectiveTargetDisplayId,
            in: displays
        )
        for display in displays {
            let w = Int(display.frame.width)
            let h = Int(display.frame.height)
            let mainTag = display.isPrimary ? " · 주 모니터" : ""
            let item = NSMenuItem(
                title: "\(display.name) (\(w)×\(h)\(mainTag))",
                action: #selector(boardDisplaySelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = ["name": display.name, "id": display.displayId] as [String: Any]
            let isSelected: Bool
            if let activeDisplay {
                isSelected = (display.displayId == activeDisplay.displayId && display.name == activeDisplay.name)
            } else {
                isSelected = (display.name == activeName)
            }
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

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchor)
        headerView.syncControlsHoverFromCursor()
    }

    @objc private func boardDisplaySelected(_ sender: NSMenuItem) {
        if let payload = sender.representedObject as? [String: Any],
           let name = payload["name"] as? String {
            onSelectDisplay?(name, payload["id"] as? UInt32)
        }
    }

    @objc private func boardCustomDisplayTapped() {
        onPromptCustomDisplay?()
    }

    private func refreshAll(highlightedCardId: UUID?, pulseHighPriority: Bool) {
        let liveCardIds = Set(snapshot.cards.map(\.id))
        expandedCardIds.formIntersection(liveCardIds)
        refreshHeaderControls()
        rebuildCanvas(highlightedCardId: highlightedCardId, pulseHighPriority: pulseHighPriority)
        updateAmbientP1Edge()
    }

    private func updateBackdropForCurrentState() {
        let now = nowProvider()
        let motionInput = motionInputProvider()
        let dimStandby = snapshot.cards.isEmpty && (
            settings.dimStandbyMode
                || settings.isQuietHoursActive(at: now, calendar: calendar)
                || settings.isFocusSyncPauseActive(at: now)
        )
        if dimStandby {
            backdropTintView.layer?.backgroundColor = BoardColors.oledBlack.cgColor
            let keepHeaderBright = !snapshot.snoozedCards.isEmpty || snapshot.watcherStatus.isPermissionDenied
            let dimAlpha: CGFloat = motionInput.increaseContrast ? 0.78 : 0.38
            headerView.alphaValue = (isHeaderHovered || keepHeaderBright) ? 1.0 : dimAlpha
        } else {
            backdropTintView.layer?.backgroundColor = BoardColors.backdrop(
                opacity: settings.backdropOpacity,
                reduceTransparency: motionInput.reduceTransparency
            ).cgColor
            headerView.alphaValue = 1.0
        }
    }

    private func rebuildCanvas(highlightedCardId: UUID?, pulseHighPriority: Bool) {
        if let sv = activeScrollView {
            savedScrollY = sv.contentView.bounds.origin.y
        }
        activeScrollView = nil
        for sub in canvasContainer.subviews {
            sub.removeFromSuperview()
        }
        cardViews.removeAll()
        botTickerView = nil
        standbyView = nil

        let totalSize = frame.size
        let pad = Self.outerPadding
        let gap = Self.cardGap
        let canvasW = max(200, totalSize.width - pad * 2)
        let canvasH = max(160, totalSize.height - BoardHeaderView.preferredHeight - pad * 2)

        let now = nowProvider()
        let motionInput = motionInputProvider()
        let viewState = presenter.buildViewState(
            snapshot: snapshot,
            settings: settings,
            boardWidth: Double(totalSize.width),
            now: now,
            calendar: calendar,
            motionInput: motionInput
        )

        if viewState.isStandby {
            savedScrollY = 0
            let standby = BoardStandbyView(
                watcherStatus: snapshot.watcherStatus,
                snoozedCards: snapshot.snoozedCards,
                settings: settings,
                dailySummary: viewState.standbyDailySummary,
                isDimStandby: viewState.isDimStandby,
                pixelShiftOffset: viewState.pixelShiftOffset,
                motionInput: motionInput,
                now: now,
                calendar: calendar,
                onOpenFullDiskAccess: { [weak self] in self?.onOpenFullDiskAccess?() },
                onTogglePause: { [weak self] in self?.onTogglePause?() },
                onWakeAllSnoozed: { [weak self] in self?.onWakeAllSnoozed?() }
            )
            canvasContainer.addSubview(standby)
            NSLayoutConstraint.activate([
                standby.leadingAnchor.constraint(equalTo: canvasContainer.leadingAnchor),
                standby.trailingAnchor.constraint(equalTo: canvasContainer.trailingAnchor),
                standby.topAnchor.constraint(equalTo: canvasContainer.topAnchor),
                standby.bottomAnchor.constraint(equalTo: canvasContainer.bottomAnchor),
            ])
            standbyView = standby
            updateBackdropForCurrentState()
            return
        }
        updateBackdropForCurrentState()

        let mainCards = snapshot.cards.filter { $0.isPinned || $0.highestPriority != .bot }
        let botCards = snapshot.cards.filter { !$0.isPinned && $0.highestPriority == .bot }

        let displayCards: [ChannelCard]
        let upperCanvasY: CGFloat
        let upperCanvasH: CGFloat

        if !mainCards.isEmpty && !botCards.isEmpty {
            let tickerH: CGFloat = ceil(38 * CGFloat(settings.fontScale.multiplier))
            let tickerGap: CGFloat = 10
            let tickerFrame = NSRect(x: pad, y: pad, width: canvasW, height: tickerH)
            let ticker = BotTickerBarView(
                frame: tickerFrame,
                botCards: botCards,
                fontMultiplier: settings.fontScale.multiplier,
                motionInput: motionInputProvider(),
                onActivate: { [weak self] anchor in
                    self?.showBotTickerMenu(from: anchor, botCards: botCards)
                },
                onDismissAll: { [weak self] in
                    self?.onDismissBotCards?()
                }
            )
            botTickerView = ticker
            canvasContainer.addSubview(ticker)

            displayCards = mainCards
            upperCanvasY = pad + tickerH + tickerGap
            upperCanvasH = max(140, canvasH - tickerH - tickerGap)
        } else {
            displayCards = snapshot.cards
            upperCanvasY = pad
            upperCanvasH = canvasH
        }

        let count = displayCards.count
        if count >= 7 {
            buildScrollableGrid(
                displayCards: displayCards,
                canvasX: pad,
                canvasY: upperCanvasY,
                canvasW: canvasW,
                canvasH: upperCanvasH,
                gap: gap,
                highlightedCardId: highlightedCardId,
                pulseHighPriority: pulseHighPriority
            )
            return
        }
        savedScrollY = 0

        let flippedCanvas = FlippedView(frame: NSRect(x: pad, y: upperCanvasY, width: canvasW, height: upperCanvasH))
        canvasContainer.addSubview(flippedCanvas)

        let specs = computeCardSpecs(count: count, width: canvasW, height: upperCanvasH, gap: gap)
        for (idx, card) in displayCards.enumerated() where idx < specs.count {
            let (rect, scale) = specs[idx]
            let isTarget = (highlightedCardId == card.id)
            let cardView = makeCardView(
                frame: rect,
                card: card,
                isHighlighted: isTarget || idx == 0,
                scale: scale,
                isDense: false
            )
            flippedCanvas.addSubview(cardView)
            cardViews.append(cardView)
            if isTarget {
                animateCardEntrance(cardView)
                if pulseHighPriority {
                    cardView.triggerBorderPulse()
                }
            }
        }
    }

    private func buildScrollableGrid(
        displayCards: [ChannelCard],
        canvasX: CGFloat,
        canvasY: CGFloat,
        canvasW: CGFloat,
        canvasH: CGFloat,
        gap: CGFloat,
        highlightedCardId: UUID?,
        pulseHighPriority: Bool
    ) {
        let scrollView = NSScrollView(frame: NSRect(x: canvasX, y: canvasY, width: canvasW, height: canvasH))
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let contentW = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : canvasW
        let cols = contentW < 840 ? 2 : 3
        let cardW = floor((contentW - gap * CGFloat(cols - 1)) / CGFloat(cols))
        let cardH: CGFloat = ceil(186 * CGFloat(settings.fontScale.multiplier))
        let rows = Int(ceil(Double(displayCards.count) / Double(cols)))
        let docH = max(canvasH, CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * gap)

        let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: contentW, height: docH))
        var highlightedRect: NSRect?
        for (idx, card) in displayCards.enumerated() {
            let row = idx / cols
            let col = idx % cols
            let x = CGFloat(col) * (cardW + gap)
            let y = CGFloat(row) * (cardH + gap)
            let rect = NSRect(x: x, y: y, width: cardW, height: cardH)
            let isTarget = (highlightedCardId == card.id)
            if isTarget {
                highlightedRect = rect
            }
            let cardView = makeCardView(
                frame: rect,
                card: card,
                isHighlighted: isTarget || idx == 0,
                scale: .compact,
                isDense: true
            )
            docView.addSubview(cardView)
            cardViews.append(cardView)
            if isTarget {
                animateCardEntrance(cardView)
                if pulseHighPriority {
                    cardView.triggerBorderPulse()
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

    // MARK: - Bot Ticker Menu

    public func buildBotTickerMenu(for botCards: [ChannelCard]) -> NSMenu {
        let menu = NSMenu()
        for card in botCards {
            let latest = card.messages.first
            let rawSnippet = (latest?.attachment?.title ?? latest?.cleanBody ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = rawSnippet.isEmpty ? "" : " — \(String(rawSnippet.prefix(34)))"
            let itemTitle = "[\(card.title)] (\(card.messages.count)건)\(snippet)"

            let item = NSMenuItem(title: itemTitle, action: #selector(botTickerOpenCard(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = card.id.uuidString
            item.toolTip = settings.useDeepLinkOnCardClick
                ? "클릭하여 해당 대화방 열기 (⌥클릭: 재로딩 없이 메신저 열기)"
                : "클릭하여 Dooray 메신저 열기 (⌥클릭: 대화방 딥링크 이동)"
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let manageRoot = NSMenuItem(title: "개별 관리 (고정 · 링크 · 숨기기 · 닫기)", action: nil, keyEquivalent: "")
        let manageSub = NSMenu()
        for card in botCards {
            let subRoot = NSMenuItem(title: "[\(card.title)] (\(card.messages.count)건)", action: nil, keyEquivalent: "")
            let sub = NSMenu()

            let pinSub = NSMenuItem(title: "📌 상단 고정", action: #selector(botTickerPinCard(_:)), keyEquivalent: "")
            pinSub.target = self
            pinSub.representedObject = card.id.uuidString
            sub.addItem(pinSub)

            if let url = card.messages.compactMap({ $0.attachment?.validLinkURL }).first {
                let linkSub = NSMenuItem(title: "🔗 첨부 링크 열기", action: #selector(botTickerOpenAttachmentLink(_:)), keyEquivalent: "")
                linkSub.target = self
                linkSub.representedObject = ["id": card.id.uuidString, "url": url] as [String: Any]
                sub.addItem(linkSub)
            }

            let muteSub = NSMenuItem(title: "🔕 이 대화방 숨기기", action: #selector(botTickerMuteChannel(_:)), keyEquivalent: "")
            muteSub.target = self
            muteSub.representedObject = card.title
            sub.addItem(muteSub)

            let dismissSub = NSMenuItem(title: "✕ 이 알림 닫기", action: #selector(botTickerDismissCard(_:)), keyEquivalent: "")
            dismissSub.target = self
            dismissSub.representedObject = card.id.uuidString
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

    private func showBotTickerMenu(from anchor: NSView, botCards: [ChannelCard]) {
        let menu = buildBotTickerMenu(for: botCards)
        let desiredY = anchor.bounds.height + 6 + menu.size.height
        let maxY = max(anchor.bounds.height + 6, frame.height - BoardHeaderView.preferredHeight - 24)
        menu.popUp(positioning: nil, at: NSPoint(x: 12, y: min(desiredY, maxY)), in: anchor)
        botTickerView?.syncHoverFromCursor()
    }

    @objc private func botTickerOpenCard(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        onCardActivate?(id, optionPressed)
    }

    @objc private func botTickerPinCard(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onCardTogglePin?(id)
    }

    @objc private func botTickerOpenAttachmentLink(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let str = info["id"] as? String,
              let id = UUID(uuidString: str),
              let url = info["url"] as? URL else { return }
        onCardOpenLink?(id, url)
    }

    @objc private func botTickerMuteChannel(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        onChannelMute?(title)
    }

    @objc private func botTickerDismissCard(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onCardDismiss?(id)
    }

    @objc private func botTickerDismissAll() {
        onDismissBotCards?()
    }

    // MARK: - Responsive Card Grid Specs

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

    private func makeCardView(
        frame: NSRect,
        card: ChannelCard,
        isHighlighted: Bool,
        scale: CardScale,
        isDense: Bool
    ) -> BoardCardView {
        let cardId = card.id
        let roomTitle = card.title
        let mentionRule = MentionRule(
            keywords: settings.mentionKeywords,
            includeChannelMention: settings.includeChannelMention
        )
        return BoardCardView(
            frame: frame,
            card: card,
            isHighlighted: isHighlighted,
            scale: scale,
            isDense: isDense,
            isExpanded: expandedCardIds.contains(cardId),
            fontMultiplier: settings.fontScale.multiplier,
            useDeepLinkOnCardClick: settings.useDeepLinkOnCardClick,
            mentionMatcher: mentionMatcher,
            mentionRule: mentionRule,
            motionInputProvider: motionInputProvider,
            snoozeOptionsProvider: snoozeOptionsProvider,
            nowProvider: nowProvider,
            calendar: calendar,
            onActivate: { [weak self] optionPressed in
                self?.onCardActivate?(cardId, optionPressed)
            },
            onDismiss: { [weak self] in
                self?.onCardDismiss?(cardId)
            },
            onMute: { [weak self] in
                self?.onChannelMute?(roomTitle)
            },
            onTogglePin: { [weak self] in
                self?.onCardTogglePin?(cardId)
            },
            onSnooze: { [weak self] duration in
                self?.onCardSnooze?(cardId, duration)
            },
            onOpenAttachmentLink: { [weak self] url in
                self?.onCardOpenLink?(cardId, url)
            },
            onToggleExpand: { [weak self] in
                guard let self else { return }
                if self.expandedCardIds.contains(cardId) {
                    self.expandedCardIds.remove(cardId)
                } else {
                    self.expandedCardIds.insert(cardId)
                }
                self.rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
            }
        )
    }

    private func animateCardEntrance(_ cardView: NSView) {
        if MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            cardView.alphaValue = 1.0
            return
        }
        cardView.alphaValue = 0.25
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cardView.animator().alphaValue = 1.0
        }
    }
}
