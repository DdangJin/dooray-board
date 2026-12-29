import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class DedicatedBoardPanel: NonActivatingOverlayPanel, NSWindowDelegate {
    private final class ScrollObserverCleanupBox: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [NSObjectProtocol] = []

        func replace(with newTokens: [NSObjectProtocol]) {
            lock.lock()
            let old = tokens
            tokens = newTokens
            lock.unlock()
            for token in old {
                NotificationCenter.default.removeObserver(token)
            }
        }

        func clear() {
            replace(with: [])
        }

        var countForTesting: Int {
            lock.lock()
            defer { lock.unlock() }
            return tokens.count
        }

        deinit {
            clear()
        }
    }
    private static let outerPadding: CGFloat = 16
    private static let cardGap: CGFloat = 12
    private static let fullScreenLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    private static let windowCornerRadius: CGFloat = 12
    private static let windowDragThreshold: CGFloat = 3

    private struct WindowInteraction {
        enum Kind {
            case move
            case resize(BoardWindowGeometry.ResizeEdges)
        }
        let kind: Kind
        let startFrame: NSRect
        let startMouse: NSPoint
        let resizeVisibleFrame: DisplayRect?
        var hasMoved = false
    }

    private enum HeaderRecoveryTarget: Equatable {
        case dismissed(UUID)
        case recent(UUID)
    }

    private var snapshot: BoardSnapshot = BoardSnapshot()
    private var headerRecoveryTarget: HeaderRecoveryTarget?
    private var settings: SettingsSnapshot {
        didSet {
            if let menu = openUnmaskedBotTickerMenu, settings.masksNotificationContent {
                openUnmaskedBotTickerMenu = nil
                menu.withdrawNotificationContent()
            }
        }
    }
    private weak var openUnmaskedBotTickerMenu: NSMenu?
    private let presenter: any BoardPresenterProtocol
    private let mentionMatcher: any MentionRangeMatching
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let snoozeOptionsProvider: @MainActor () -> [(title: String, wakeAt: Date)]
    private let displaysProvider: @MainActor () -> [DisplayDescriptor]
    private let nowProvider: () -> Date
    private let calendar: Calendar

    private let clockTimer = MainActorTimerBox()
    private var cardViews: [BoardCardView] = []
    private var cardViewsById: [UUID: BoardCardView] = [:]
    private weak var backgroundEffectView: NSVisualEffectView?
    private weak var flatCanvasView: FlippedView?
    private weak var gridDocView: FlippedView?
    private weak var activeScrollView: NSScrollView?
    private var savedScrollY: CGFloat = 0
    private var isUserLiveScrolling = false
    private let scrollObserverBox = ScrollObserverCleanupBox()
    private var clockTimerFireInterval: TimeInterval?
    private var expandedCardIds: Set<UUID> = []
    private var isDisplaySleeping = false
    private var isOcclusionVisible = false
    private var cardAnimationsPaused: Bool { isDisplaySleeping || !isOcclusionVisible }
    private var isHeaderHovered = false
    private var lastAmbientP1Signature: String?
    public private(set) var placement: BoardPlacement = .fullScreen
    public private(set) var isAlwaysOnTop = false
    private var resizeHandles: [BoardWindowResizeHandleView] = []
    private var windowInteraction: WindowInteraction?
    var windowMouseLocationForTesting: (() -> NSPoint)?
    private var windowMouseLocation: NSPoint { windowMouseLocationForTesting?() ?? NSEvent.mouseLocation }

    public var undoToastToolTipForTesting: String? { undoToastButton.toolTip }
    public var isAmbientP1EdgeHiddenForTesting: Bool { ambientP1EdgeView.isHidden }

    private final class HoverTrackingBarView: NSView {
        var onHoverChanged: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            _ = reinstallHoverTrackingArea(&trackingArea)
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            onHoverChanged?(false)
        }

        override func viewDidHide() {
            super.viewDidHide()
            onHoverChanged?(false)
        }
    }

    private let backdropTintView = NSView()
    private let ambientP1EdgeView = NSView()
    private let headerView: BoardHeaderView
    private let canvasContainer = NSView()

    private let undoToastBar = HoverTrackingBarView()
    private var undoToastSurface: NSView?
    private var undoToastSurfaceHost: NSView?
    private var undoToastStack: NSStackView?
    private var undoToastReduceTransparency: Bool?
    private let undoToastLabel = NSTextField(labelWithString: "")
    private let undoToastButton: PillActionButton
    private let undoToastWorkItem = WorkItemBox()
    private var hasScheduledUndoDismiss = false
    private var isUndoToastHovered = false
    private var undoToastDismissRemainingDuration: TimeInterval = 4.0
    private var undoToastDismissStartedAt: Date?
    private var undoToastBottomConstraint: NSLayoutConstraint?
    private var undoToastCustomAction: (() -> Void)?
    private var undoToastMaskedMessage: String?

    private weak var standbyView: BoardStandbyView?
    public private(set) var standbyViewRebuildCountForTesting: Int = 0
    private weak var botTickerView: BotTickerBarView?
    var botTickerOptionPressed: () -> Bool = {
        NSApp.currentEvent?.modifierFlags.contains(.option) == true
    }

    private var deferredCanvasUpdate: (highlightedCardId: UUID?, pulseHighPriority: Bool)?
    private var canvasMasksPrivateContent = false

    public var onCardActivate: ((UUID, Bool) -> Void)?
    var cardRoomOpening: ((UUID) -> CardRoomOpening)?
    public var onCardDismiss: ((UUID) -> Void)?
    var resolveRoomMuteTarget: (DoorayNotification) -> RoomMuteTarget? = RoomRuleSelection.target
    package var onChannelMute: ((RoomMuteTarget) -> Void)?
    package var onChannelMuteTemporarily: ((RoomMuteTarget, TimeInterval) -> Void)?
    package var onChannelUnmute: ((RoomMuteTarget) -> Void)?
    package var onChannelUnmuteTemporary: ((RoomMuteTarget) -> Void)?
    public var onCardTogglePin: ((UUID) -> Void)?
    public var onCardSnooze: ((UUID, SnoozeSchedule) -> Void)?
    public var onWakeSnoozedCard: ((UUID) -> Void)?
    public var onWakeAllSnoozed: (() -> Void)?
    public var onCardOpenLink: ((UUID, URL) -> Void)?
    public var onDismissBotCards: (() -> Void)?
    public var onHideBoard: (() -> Void)?
    public var onSelectDisplay: ((DisplayDescriptor) -> Void)?
    public var onSelectBoardPlacement: ((BoardPlacement) -> Void)?
    public var onToggleBoardWindowAlwaysOnTop: (() -> Void)?
    public var onPromptCustomDisplay: (() -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onOpenMessenger: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var onPauseDuration: ((Int) -> Void)?
    public var onTogglePrivacyMode: (() -> Void)?
    public var onToggleVIPChannel: ((RoomMuteTarget) -> Void)?
    public var onResetFilterToAll: (() -> Void)?
    public var onCycleFilterMode: (() -> Void)?
    public var onPauseStateTransition: (() -> Void)?
    public var onUndoDismissed: (() -> Void)?
    var onRecallNotification: ((UUID) -> Void)?
    public var onRestoreDismissedCard: ((UUID) -> Void)?
    public var onClearAll: ((Bool) -> Void)?
    /// Fired once when a user drag or resize of the window-mode board ends, with the final frame.
    var onWindowFrameCommitted: ((_ frame: NSRect, _ wasMove: Bool) -> Void)?
    var onWindowPressReleased: (() -> Void)?
    /// Window mode only: non-drag recovery and VoiceOver paths for moving/resizing the board window.
    public var onResetWindowFrame: (() -> Void)?
    public var onStepResizeWindow: ((_ grow: Bool) -> Void)?

    public static let resetWindowFrameTitle = "보드 창 위치·크기 초기화"

    public init(
        frame: NSRect,
        settings: SettingsSnapshot = SettingsSnapshot(),
        presenter: any BoardPresenterProtocol = DefaultBoardPresenter(),
        mentionMatcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        snoozeOptionsProvider: (@MainActor () -> [(title: String, wakeAt: Date)])? = nil,
        displaysProvider: (@MainActor () -> [DisplayDescriptor])? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let resolvedDisplaysProvider: @MainActor () -> [DisplayDescriptor] = displaysProvider ?? { ScreenBridge.descriptors() }
        let resolvedMotionInputProvider: @MainActor () -> AccessibilityMotionInput =
            motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.settings = settings
        self.presenter = presenter
        self.mentionMatcher = mentionMatcher
        self.motionInputProvider = resolvedMotionInputProvider
        self.snoozeOptionsProvider = snoozeOptionsProvider ?? { BoardFormatters.contextualSnoozeOptions(now: nowProvider(), calendar: calendar) }
        self.displaysProvider = resolvedDisplaysProvider
        self.nowProvider = nowProvider
        self.calendar = calendar

        let targetDisplayTitle = Self.resolvedDisplayTitle(settings: settings, displays: resolvedDisplaysProvider())
        self.headerView = BoardHeaderView(
            boardWidth: frame.width,
            targetDisplayTitle: targetDisplayTitle,
            motionInputProvider: resolvedMotionInputProvider
        )
        self.undoToastButton = PillActionButton(
            title: "실행 취소",
            leadingSymbol: "arrow.uturn.backward",
            fontSize: 11.5,
            iconSize: 11,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 8,
            baseAlpha: 0.22,
            hoverAlpha: 0.36,
            borderAlpha: 0.34,
            toolTip: "방금 확인 처리한 카드 복원"
        )

        super.init(contentRect: frame)

        self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        self.level = Self.fullScreenLevel
        self.hasShadow = false
        self.isMovable = false
        self.isMovableByWindowBackground = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false
        self.delegate = self

        buildShell(size: frame.size)
        wireHeaderCallbacks()
        refreshAll(highlightedCardId: nil, pulseHighPriority: false)
        isOcclusionVisible = occlusionState.contains(.visible)
        updateClockSchedule()
    }

    deinit {
        clockTimer.invalidate()
        undoToastWorkItem.cancel()
        scrollObserverBox.clear()
    }

    @MainActor
    final class ReleaseProbe {
        private struct CardReference {
            weak var view: BoardCardView?
        }
        private weak var panel: DedicatedBoardPanel?
        private let cards: [CardReference]

        init(_ panel: DedicatedBoardPanel) {
            self.panel = panel
            cards = panel.cardViews.map { CardReference(view: $0) }
        }

        var panelAlive: Bool { panel != nil }
        var totalCards: Int { cards.count }
        var liveCards: Int { cards.reduce(0) { $0 + ($1.view == nil ? 0 : 1) } }
    }

    override public func close() {
        delegate = nil
        windowInteraction = nil
        clockTimer.invalidate()
        clockTimerFireInterval = nil
        hideUndoToast(animated: false)
        scrollObserverBox.clear()
        // AppKit may outlive the close callback. A closed panel no longer needs its message graph.
        for card in cardViews { card.setAnimationsPaused(true) }
        canvasContainer.subviews.forEach { $0.removeFromSuperview() }
        cardViewsById.removeAll()
        cardViews.removeAll()
        snapshot = BoardSnapshot()
        super.close()
    }

    // MARK: - Testing Inspection Helpers

    public var headerLeftFrameForTesting: NSRect { headerView.headerLeftFrame }
    public var headerRightFrameForTesting: NSRect { headerView.headerRightFrame }
    public var isClockTimerRunningForTesting: Bool { clockTimer.isRunning }
    public var botTickerFrameForTesting: NSRect? { botTickerView?.frame }
    public var botTickerViewForTesting: BotTickerBarView? { botTickerView }
    public var botTickerLayoutIssuesForTesting: [String] { botTickerView?.layoutIssuesForTesting ?? ["missing ticker"] }
    public var clockTimerFireIntervalForTesting: TimeInterval? { clockTimerFireInterval }
    func fireClockTimerForTesting() { clockTimer.fireForTesting() }
    public var cardViewsForTesting: [BoardCardView] { cardViews }
    public var standbyViewForTesting: BoardStandbyView? { standbyView }
    public var undoToastBottomOffsetForTesting: CGFloat {
        undoToastBottomConstraint?.constant ?? -24
    }
    public var ambientEdgeRemovedOnCompletionForTesting: Bool {
        ambientP1EdgeView.layer?.animation(forKey: "ambientBreathing")?.isRemovedOnCompletion ?? true
    }
    public var scrollObserverCountForTesting: Int {
        scrollObserverBox.countForTesting
    }
    public var undoToastMessageForTesting: String {
        undoToastLabel.stringValue
    }
    public var hasScheduledUndoDismissForTesting: Bool {
        hasScheduledUndoDismiss
    }
    public func setUndoToastHoveredForTesting(_ hovered: Bool) {
        handleUndoToastHoverChanged(hovered)
    }
    public var isUndoToastOpaqueSurfaceForTesting: Bool {
        (undoToastSurface as? NSVisualEffectView)?.state == .inactive && undoToastReduceTransparency == true
    }
    public var headerStatusTextForTesting: String {
        headerView.statusTextForTesting
    }
    public var headerViewForTesting: BoardHeaderView {
        headerView
    }
    public var filterCycleButtonHasActiveTintForTesting: Bool {
        headerView.filterCycleButtonHasActiveTintForTesting
    }
    public var backdropEffectStateForTesting: NSVisualEffectView.State? { backgroundEffectView?.state }
    public var isUndoToastVisibleForTesting: Bool { !undoToastBar.isHidden && undoToastBar.alphaValue > 0.01 }
    public var isAmbientP1EdgeVisibleForTesting: Bool { !ambientP1EdgeView.isHidden }
    public var isAmbientP1BreathingForTesting: Bool { ambientP1EdgeView.layer?.animation(forKey: "ambientBreathing") != nil }
    public var ambientP1RepeatCountForTesting: Float? {
        ambientP1EdgeView.layer?.animation(forKey: "ambientBreathing")?.repeatCount
    }
    public var ambientP1EdgeColorForTesting: NSColor? {
        ambientP1EdgeView.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }
    }

    public func showUndoToastForTesting(message: String = "카드를 확인 처리했습니다") {
        showUndoToast(message: message) { [weak self] in self?.onUndoDismissed?() }
    }

    public func triggerUndoToastTapForTesting() {
        handleUndoToastTap()
    }

    public func botTickerMenuForTesting(for botCards: [ChannelCard]) -> NSMenu {
        buildBotTickerMenu(for: botCards)
    }

    public var resizeHandleEdgesForTesting: [BoardWindowGeometry.ResizeEdges] { resizeHandles.map(\.edges) }

    public func isWindowDragSurfaceForTesting(atWindowPoint point: NSPoint) -> Bool {
        isWindowDragSurface(hitTestContent(atWindowPoint: point))
    }

    public func resizeEdgesForTesting(atWindowPoint point: NSPoint) -> BoardWindowGeometry.ResizeEdges? {
        (hitTestContent(atWindowPoint: point) as? BoardWindowResizeHandleView)?.edges
    }

    /// Swaps the background-cursor opt-in and clears its cached outcome; pass `nil` to restore the real SPI call.
    public static func setBackgroundCursorEnablerForTesting(_ enabler: (@MainActor () -> Bool)?) {
        BackgroundCursorBridge.reset(enabler: enabler ?? BackgroundCursorBridge.enableViaSPI)
    }

    public func displayMenuForTesting() -> NSMenu {
        buildDisplayMenu()
    }

    public var headerDisplayButtonAccessibilityActionsForTesting: [NSAccessibilityCustomAction] {
        headerView.displayAccessibilityActionsForTesting
    }

    /// Drives the same move/resize path as real mouse events, with explicit screen-space mouse points.
    public func simulateWindowInteractionForTesting(
        resizeEdges: BoardWindowGeometry.ResizeEdges? = nil,
        mouseFrom start: NSPoint,
        to end: NSPoint,
        finish: Bool = true
    ) {
        beginWindowInteraction(resizeEdges.map { .resize($0) } ?? .move, mouse: start)
        continueWindowInteraction(mouse: end)
        if finish {
            endWindowInteraction()
        }
    }

    public func finishWindowInteractionForTesting() {
        endWindowInteraction()
    }

    // MARK: - Public Lifecycle & Update API

    public func updateSharingType(hideFromScreenSharing: Bool) {
        settings.hideFromScreenSharing = hideFromScreenSharing
        sharingType = hideFromScreenSharing ? .none : .readOnly
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        // Mouse-up can be lost during sleep. Restore the frame without committing the gesture.
        if sleeping { endWindowInteraction(cancelled: true) }
        syncWindowActivity()
    }

    public func windowDidChangeOcclusionState(_ notification: Notification) {
        setOcclusionVisible(occlusionState.contains(.visible))
    }

    func setOcclusionVisible(_ visible: Bool) {
        guard isOcclusionVisible != visible else { return }
        isOcclusionVisible = visible
        syncWindowActivity()
    }

    private func syncWindowActivity() {
        syncClockTimerState()
        updateAmbientP1Edge()
        let paused = cardAnimationsPaused
        for cardView in cardViews {
            cardView.setAnimationsPaused(paused)
        }
    }

    public var isWindowInteractionActive: Bool { windowInteraction != nil }

    /// Switches between the full-display overlay and the movable, resizable window mode.
    /// Both stay non-activating (`canBecomeKey == false`); only level, movability and chrome change.
    public func applyPlacement(_ placement: BoardPlacement, alwaysOnTop: Bool) {
        let onTop = placement == .window && alwaysOnTop
        guard placement != self.placement || onTop != isAlwaysOnTop else { return }
        if placement != self.placement {
            windowInteraction = nil
        }
        self.placement = placement
        self.isAlwaysOnTop = onTop
        switch placement {
        case .fullScreen:
            isFloatingPanel = true
            level = Self.fullScreenLevel
            isMovable = false
            hasShadow = false
        case .window:
            // NSPanel.isFloatingPanel rewrites `level`, so it must be set before the explicit level.
            isFloatingPanel = onTop
            level = onTop ? .floating : .normal
            isMovable = true
            hasShadow = true
        }
        syncResizeHandles()
        applyWindowChrome()
        headerView.setDisplayAccessibilityActions(windowAccessibilityActions())
    }

    override public func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        windowAccessibilityActions()
    }

    private func windowAccessibilityActions() -> [NSAccessibilityCustomAction] {
        guard placement == .window else { return [] }
        return [
            NSAccessibilityCustomAction(name: "창 크게") { [weak self] in
                self?.onStepResizeWindow?(true)
                return true
            },
            NSAccessibilityCustomAction(name: "창 작게") { [weak self] in
                self?.onStepResizeWindow?(false)
                return true
            },
            NSAccessibilityCustomAction(name: Self.resetWindowFrameTitle) { [weak self] in
                self?.onResetWindowFrame?()
                return true
            },
        ]
    }

    override public func sendEvent(_ event: NSEvent) {
        if placement == .window {
            handleWindowModeMouseEvent(event)
        }
        super.sendEvent(event)
    }

    private func handleWindowModeMouseEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            // A never-key panel is not raised by AppKit on click; raise it like a normal window would be.
            if !isAlwaysOnTop {
                orderFrontRegardless()
            }
            let hit = hitTestContent(atWindowPoint: event.locationInWindow)
            if let handle = hit as? BoardWindowResizeHandleView {
                beginWindowInteraction(.resize(handle.edges), mouse: windowMouseLocation)
            } else if isWindowDragSurface(hit) {
                beginWindowInteraction(.move, mouse: windowMouseLocation)
            }
        case .leftMouseDragged:
            if case .resize(let edges)? = windowInteraction?.kind {
                // The pointer can outrun the handle; keep the resize cursor for the whole drag.
                BoardWindowResizeHandleView.cursor(for: edges).set()
            }
            continueWindowInteraction(mouse: windowMouseLocation)
        case .leftMouseUp:
            let wasResizing: Bool
            if case .resize? = windowInteraction?.kind { wasResizing = true } else { wasResizing = false }
            endWindowInteraction()
            if wasResizing {
                let handle = hitTestContent(atWindowPoint: event.locationInWindow) as? BoardWindowResizeHandleView
                (handle?.resizeCursor ?? NSCursor.arrow).set()
            }
        default:
            break
        }
    }

    private func hitTestContent(atWindowPoint point: NSPoint) -> NSView? {
        guard let root = contentView else { return nil }
        return root.hitTest(root.superview?.convert(point, from: nil) ?? point)
    }

    /// Only passive surfaces start a window drag, so cards and controls keep their own mouse handling.
    private func isWindowDragSurface(_ view: NSView?) -> Bool {
        guard placement == .window, let root = contentView else { return false }
        var current = view
        while let candidate = current {
            // The grid document is board background; its enclosing clip and scroll views are not.
            // The traversal still rejects a card or control before it can reach the document.
            if candidate === root || candidate === gridDocView { return true }
            guard Self.isPassiveSurface(candidate) else { return false }
            current = candidate.superview
        }
        return false
    }

    private static func isPassiveSurface(_ view: NSView) -> Bool {
        if let field = view as? NSTextField {
            return !field.isEditable && !field.isSelectable
        }
        if let image = view as? NSImageView {
            return !image.isEditable
        }
        if view is NSControl || view is NSScrollView || view is NSClipView {
            return false
        }
        if view is BoardHeaderView || view is BoardStandbyView || view is FlippedView
            || view is NSStackView || view is NSVisualEffectView {
            return true
        }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), view is NSGlassEffectView || view is NSGlassEffectContainerView {
            return true
        }
        #endif
        return type(of: view) == NSView.self
    }

    private func beginWindowInteraction(_ kind: WindowInteraction.Kind, mouse: NSPoint) {
        guard placement == .window, !isDisplaySleeping else { return }
        let resizeVisibleFrame: DisplayRect?
        if case .resize = kind {
            resizeVisibleFrame = BoardWindowGeometry.holdingDisplay(
                for: DisplayRect(nsRect: frame), in: displaysProvider()
            )?.visibleFrame
        } else {
            resizeVisibleFrame = nil
        }
        windowInteraction = WindowInteraction(
            kind: kind, startFrame: frame, startMouse: mouse, resizeVisibleFrame: resizeVisibleFrame
        )
    }

    private func continueWindowInteraction(mouse: NSPoint) {
        guard var interaction = windowInteraction else { return }
        let dx = mouse.x - interaction.startMouse.x
        let dy = mouse.y - interaction.startMouse.y
        if !interaction.hasMoved {
            guard hypot(dx, dy) >= Self.windowDragThreshold else { return }
            interaction.hasMoved = true
            windowInteraction = interaction
        }
        switch interaction.kind {
        case .move:
            setFrameOrigin(NSPoint(x: interaction.startFrame.minX + dx, y: interaction.startFrame.minY + dy))
        case .resize(let edges):
            // Reflow the controls across breakpoints; rebuild the card canvas only on mouse-up.
            let previousHeaderLayout = HeaderLayoutCompactness.forWidth(Double(frame.width))
            let resized = BoardWindowGeometry.resized(
                DisplayRect(nsRect: interaction.startFrame),
                edges: edges,
                dx: Double(dx),
                dy: Double(dy),
                visibleFrame: interaction.resizeVisibleFrame
            )
            setFrame(NSRect(displayRect: resized), display: true)
            if previousHeaderLayout != HeaderLayoutCompactness.forWidth(resized.width) {
                refreshHeaderControls()
            }
        }
    }

    private func endWindowInteraction(cancelled: Bool = false) {
        guard let interaction = windowInteraction else { return }
        windowInteraction = nil
        let wasMove = switch interaction.kind {
        case .move: true
        case .resize: false
        }
        if cancelled {
            if frame != interaction.startFrame {
                setFrame(interaction.startFrame, display: true)
            }
            if !wasMove, isOcclusionVisible {
                NSCursor.arrow.set()
            }
        }
        let resized = !wasMove && interaction.hasMoved
        if resized {
            refreshHeaderControls()
        }
        if resized || deferredCanvasUpdate != nil {
            rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
        }
        guard interaction.hasMoved else {
            if !cancelled { onWindowPressReleased?() }
            return
        }
        invalidateShadow()
        if !cancelled {
            onWindowFrameCommitted?(frame, wasMove)
        }
    }

    private func syncResizeHandles() {
        guard let root = contentView else { return }
        if placement == .window {
            guard resizeHandles.isEmpty else { return }
            BackgroundCursorBridge.ensureEnabled()
            let handles = BoardWindowResizeHandleView.makeAll()
            for handle in handles {
                handle.layout(in: root.bounds)
                root.addSubview(handle)
            }
            resizeHandles = handles
        } else {
            for handle in resizeHandles {
                handle.removeFromSuperview()
            }
            resizeHandles = []
        }
    }

    private func applyWindowChrome() {
        guard let root = contentView else { return }
        let isWindow = placement == .window
        root.wantsLayer = true
        root.layer?.cornerRadius = isWindow ? Self.windowCornerRadius : 0
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = isWindow
        root.layer?.borderWidth = isWindow ? 1 : 0
        root.layer?.borderColor = isWindow
            ? BoardColors.textWhite(alpha: motionInputProvider().increaseContrast ? 0.42 : 0.16).cgColor
            : nil
        backgroundEffectView?.maskImage = isWindow ? Self.roundedMaskImage(radius: Self.windowCornerRadius) : nil
        invalidateShadow()
    }

    private static func roundedMaskImage(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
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
        maskOpenUndoToastIfNeeded()
        self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        refreshAll(highlightedCardId: highlightedCardId, pulseHighPriority: pulseHighPriority)
    }

    public func update(
        frame: NSRect,
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        highlightedCardId: UUID? = nil,
        pulseHighPriority: Bool = false
    ) {
        if self.frame != frame {
            setFrame(frame, display: true)
        }
        update(
            snapshot: snapshot,
            settings: settings,
            highlightedCardId: highlightedCardId,
            pulseHighPriority: pulseHighPriority
        )
    }

    public func jumpToFirstHighPriorityCard() {
        guard let targetIdx = snapshot.cards.firstIndex(where: { $0.highestPriority.isHighPriority }) else {
            return
        }
        let targetId = snapshot.cards[targetIdx].id
        if let sv = activeScrollView,
           let targetView = cardViewsById[targetId] {
            let docH = sv.documentView?.bounds.height ?? 0
            let visH = sv.contentView.bounds.height
            let maxY = max(0, docH - visH)
            let targetY = min(maxY, max(0, targetView.frame.minY - 12))
            sv.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            sv.reflectScrolledClipView(sv.contentView)
            savedScrollY = targetY
        }
        cardViewsById[targetId]?.triggerBorderPulse()
    }

    public func updateConnectionStatus(_ status: ServerConnectionStatus) {
        snapshot.connectionStatus = status
        refreshHeaderControls()
        if snapshot.cards.isEmpty {
            rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
        }
    }

    func refreshRecallHistory(_ recentNotifications: [DoorayNotification]) {
        let now = nowProvider()
        let previous = snapshot.dismissedHistory.isEmpty
            ? snapshot.nextReplayableNotification(settings: settings, at: now) : nil
        snapshot.recentNotifications = recentNotifications
        guard snapshot.dismissedHistory.isEmpty else { return }
        let current = snapshot.nextReplayableNotification(settings: settings, at: now)
        let target: HeaderRecoveryTarget? = current.map { .recent($0.id) }
        if headerRecoveryTarget != target || previous?.title != current?.title || previous?.thread != current?.thread {
            refreshHeaderControls()
        }
    }

    public func refreshHeaderControls() {
        let now = nowProvider()
        let title = Self.resolvedDisplayTitle(settings: settings, displays: displaysProvider())
        let undo = snapshot.dismissedHistory.first
        let recall = undo == nil ? snapshot.nextReplayableNotification(settings: settings, at: now) : nil
        let recoveryTarget: HeaderRecoveryTarget? = undo.map { .dismissed($0.id) } ?? recall.map { .recent($0.id) }
        if headerRecoveryTarget != recoveryTarget {
            headerView.cancelUndoPress()
            headerRecoveryTarget = recoveryTarget
        }
        headerView.update(
            cards: snapshot.cards,
            snoozedCards: snapshot.snoozedCards,
            connectionStatus: snapshot.connectionStatus,
            undoTitle: undo?.title,
            recallTitle: recall?.title,
            settings: settings,
            targetDisplayTitle: title,
            boardWidth: frame.width,
            now: now,
            calendar: calendar,
            undoThread: undo?.thread,
            recallThread: recall?.thread
        )
    }

    func updateShortcutHints(enabled: Bool) {
        settings.enableGlobalHotKeys = enabled
        headerView.updateShortcutHints(enabled: enabled)
    }

    public func refreshPauseState(settings: SettingsSnapshot) {
        self.settings = settings
        maskOpenUndoToastIfNeeded()
        refreshHeaderControls()
        if snapshot.cards.isEmpty {
            rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
        } else {
            updateBackdropForCurrentState()
        }
    }

    public func refreshClock() {
        updateClocks()
        for cardView in cardViews {
            cardView.refreshMessageTimestamps()
        }
    }

    func refreshOpenActionHints() {
        for cardView in cardViews {
            cardView.refreshOpenActionHint()
        }
    }

    public func refreshAppearance(settings: SettingsSnapshot? = nil) {
        if let settings {
            self.settings = settings
            self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        }
        maskOpenUndoToastIfNeeded()
        let motionInput = motionInputProvider()
        rebuildUndoToastSurfaceIfNeeded(motionInput: motionInput)
        updateBackdropForCurrentState()
        if placement == .window {
            applyWindowChrome()
        }
        refreshHeaderControls()
        rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false, motionInput: motionInput)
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

    private var shouldRunClockTimer: Bool {
        !isDisplaySleeping && isOcclusionVisible
    }

    private func syncClockTimerState() {
        if shouldRunClockTimer {
            updateClocks()
        }
        updateClockSchedule()
    }

    private func updateClockSchedule() {
        if shouldRunClockTimer {
            if !clockTimer.isRunning {
                startClockTimer()
            }
        } else {
            clockTimer.invalidate()
            clockTimerFireInterval = nil
        }
    }

    private func startClockTimer() {
        let now = nowProvider()
        let sec = calendar.component(.second, from: now)
        let interval = max(0.5, 60.0 - Double(sec) + 0.1)
        clockTimerFireInterval = interval
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clockTimer.invalidate()
                self.clockTimerFireInterval = nil
                self.updateClocks()
                self.updateClockSchedule()
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        clockTimer.set(timer)
    }

    private func updateClockLabelsOnly() {
        let now = nowProvider()
        headerView.updateClock(now: now, calendar: calendar)
        if let standbyView {
            let motionInput = motionInputProvider()
            let viewState = presenter.buildViewState(
                snapshot: snapshot,
                settings: settings,
                boardWidth: Double(frame.width),
                now: now,
                calendar: calendar,
                motionInput: motionInput
            )
            standbyView.updateClock(
                now: now,
                calendar: calendar,
                dailySummary: viewState.standbyDailySummary,
                isDimStandby: viewState.isDimStandby,
                pixelShiftOffset: viewState.pixelShiftOffset,
                motionInput: motionInput
            )
        }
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
        self.backgroundEffectView = effectView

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
            self.updateBackdropForCurrentState()
        }
        backdropTintView.addSubview(headerView)

        canvasContainer.translatesAutoresizingMaskIntoConstraints = false
        backdropTintView.addSubview(canvasContainer)

        ambientP1EdgeView.translatesAutoresizingMaskIntoConstraints = false
        ambientP1EdgeView.wantsLayer = true
        ambientP1EdgeView.isHidden = true
        backdropTintView.addSubview(ambientP1EdgeView)

        configureUndoToastBar()
        backdropTintView.addSubview(undoToastBar)

        let bottomConstraint = undoToastBar.bottomAnchor.constraint(equalTo: backdropTintView.bottomAnchor, constant: -24)
        self.undoToastBottomConstraint = bottomConstraint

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

            undoToastBar.centerXAnchor.constraint(equalTo: backdropTintView.centerXAnchor),
            bottomConstraint,
        ])

        self.contentView = effectView
    }

    private func configureUndoToastBar() {
        let motionInput = motionInputProvider()
        undoToastBar.translatesAutoresizingMaskIntoConstraints = false
        undoToastBar.wantsLayer = true
        undoToastBar.isHidden = true
        undoToastBar.alphaValue = 0
        undoToastBar.onHoverChanged = { [weak self] hovered in
            self?.handleUndoToastHoverChanged(hovered)
        }

        undoToastLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        undoToastLabel.textColor = BoardColors.textPrimary
        undoToastLabel.lineBreakMode = .byTruncatingTail
        undoToastLabel.maximumNumberOfLines = 1
        undoToastLabel.isSelectable = false

        undoToastButton.isEnabled = false
        undoToastButton.onTap = { [weak self] in
            self?.handleUndoToastTap()
        }

        let stack = NSStackView(views: [undoToastLabel, undoToastButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 12
        self.undoToastStack = stack

        rebuildUndoToastSurfaceIfNeeded(motionInput: motionInput)
    }

    private func rebuildUndoToastSurfaceIfNeeded(motionInput: AccessibilityMotionInput) {
        let isNativeGlass: Bool = {
            #if canImport(FoundationModels)
            if !motionInput.reduceTransparency, #available(macOS 26.0, *) {
                return true
            }
            #endif
            return false
        }()
        if isNativeGlass {
            undoToastBar.layer?.borderWidth = 0
            undoToastBar.layer?.borderColor = nil
            undoToastBar.layer?.masksToBounds = false
        } else {
            undoToastBar.layer?.cornerRadius = 12
            undoToastBar.layer?.cornerCurve = .continuous
            undoToastBar.layer?.masksToBounds = true
            undoToastBar.layer?.borderWidth = 1
            undoToastBar.layer?.borderColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.36 : 0.24).cgColor
        }
        if undoToastSurface != nil, undoToastReduceTransparency == motionInput.reduceTransparency {
            return
        }
        undoToastStack?.removeFromSuperview()
        undoToastSurface?.removeFromSuperview()

        let surface = GlassSurfaceFactory.makeSurface(
            frame: NSRect(x: 0, y: 0, width: 260, height: 38),
            cornerRadius: 12,
            tintColor: NSColor(calibratedWhite: 0.12, alpha: 0.36),
            reduceTransparency: motionInput.reduceTransparency,
            fallbackMaterial: .hudWindow
        )
        surface.container.translatesAutoresizingMaskIntoConstraints = false
        undoToastBar.addSubview(surface.container)
        self.undoToastSurface = surface.container
        self.undoToastSurfaceHost = surface.contentHost
        self.undoToastReduceTransparency = motionInput.reduceTransparency

        NSLayoutConstraint.activate([
            surface.container.leadingAnchor.constraint(equalTo: undoToastBar.leadingAnchor),
            surface.container.trailingAnchor.constraint(equalTo: undoToastBar.trailingAnchor),
            surface.container.topAnchor.constraint(equalTo: undoToastBar.topAnchor),
            surface.container.bottomAnchor.constraint(equalTo: undoToastBar.bottomAnchor),
        ])

        if let stack = undoToastStack {
            surface.contentHost.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: surface.contentHost.leadingAnchor, constant: 14),
                stack.trailingAnchor.constraint(equalTo: surface.contentHost.trailingAnchor, constant: -10),
                stack.topAnchor.constraint(equalTo: surface.contentHost.topAnchor, constant: 7),
                stack.bottomAnchor.constraint(equalTo: surface.contentHost.bottomAnchor, constant: -7),
            ])
        }
    }

    public func showCatchUpToast(count: Int, onShowAll: @escaping () -> Void) {
        guard count > 0 else { return }
        showUndoToast(
            message: "일시정지 중 도착한 알림 \(count)건",
            buttonTitle: "보기",
            buttonSymbol: "tray.and.arrow.down",
            buttonToolTip: "일시정지 중 도착한 알림 보드에 표시",
            duration: 6.0,
            customAction: onShowAll
        )
    }

    private func showRoomUndoToast(
        title: String,
        thread: ThreadIdentity?,
        action: String,
        buttonToolTip: String = "방금 확인 처리한 카드 복원",
        duration: TimeInterval = 4.0,
        customAction: @escaping () -> Void
    ) {
        let visibleTitle = ChannelTitleMatcher.displayTitle(title)
        let maskedTitle = ChannelTitleMatcher.displayTitle(
            thread?.parentRoom ?? title,
            hidingThreadTopic: thread == nil
        )
        showUndoToast(
            message: "'\(visibleTitle)' \(action)",
            maskedMessage: maskedTitle == visibleTitle ? nil : "'\(maskedTitle)' \(action)",
            buttonToolTip: buttonToolTip,
            duration: duration,
            customAction: customAction
        )
    }

    private func dismissWithUndoToast(message: String, dismiss: () -> Void) {
        let visibleCards = snapshot.cards
        dismiss()
        guard let id = snapshot.dismissedHistory.first?.id,
              visibleCards.contains(where: { $0.id == id }) else { return }
        showUndoToast(message: message) { [weak self] in self?.onRestoreDismissedCard?(id) }
    }

    private func dismissBotCardsWithUndoToast(message: String) {
        dismissWithUndoToast(message: message) { onDismissBotCards?() }
    }

    private func showUndoToast(
        message: String,
        maskedMessage: String? = nil,
        buttonTitle: String = "실행 취소",
        buttonSymbol: String = "arrow.uturn.backward",
        buttonToolTip: String = "방금 확인 처리한 카드 복원",
        duration: TimeInterval = 4.0,
        customAction: @escaping () -> Void
    ) {
        undoToastWorkItem.cancel()
        undoToastButton.cancelPress()
        undoToastButton.isEnabled = true
        undoToastCustomAction = customAction
        let displayedMessage = settings.masksNotificationContent ? (maskedMessage ?? message) : message
        undoToastMaskedMessage = settings.masksNotificationContent ? nil : maskedMessage
        undoToastLabel.stringValue = displayedMessage
        undoToastButton.setLeadingSymbol(buttonSymbol, animated: false)
        undoToastButton.setTitle(buttonTitle, toolTip: buttonToolTip)
        undoToastBar.isHidden = false
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [
                .announcement: displayedMessage,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
        if MotionPolicy.shouldReduceMotion(input: motionInputProvider()) || !isVisible {
            undoToastBar.alphaValue = 1.0
        } else {
            undoToastBar.alphaValue = 0.0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                undoToastBar.animator().alphaValue = 1.0
            }
        }
        let dismissItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.hasScheduledUndoDismiss = false
                self?.hideUndoToast(animated: true)
            }
        }
        undoToastDismissRemainingDuration = duration
        undoToastDismissStartedAt = nowProvider()
        if isUndoToastHovered {
            hasScheduledUndoDismiss = false
            undoToastWorkItem.cancel()
        } else {
            hasScheduledUndoDismiss = true
            undoToastWorkItem.replace(with: dismissItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: dismissItem)
        }
    }

    private func maskOpenUndoToastIfNeeded() {
        guard settings.masksNotificationContent, let maskedMessage = undoToastMaskedMessage else { return }
        undoToastLabel.stringValue = maskedMessage
        undoToastMaskedMessage = nil
    }

    private func handleUndoToastHoverChanged(_ hovered: Bool) {
        isUndoToastHovered = hovered
        guard undoToastButton.isEnabled else {
            hasScheduledUndoDismiss = false
            undoToastWorkItem.cancel()
            return
        }
        if hovered {
            if let started = undoToastDismissStartedAt {
                let elapsed = max(0, nowProvider().timeIntervalSince(started))
                undoToastDismissRemainingDuration = max(0.8, undoToastDismissRemainingDuration - elapsed)
            }
            hasScheduledUndoDismiss = false
            undoToastWorkItem.cancel()
        } else {
            let resumeDur = max(0.8, undoToastDismissRemainingDuration)
            undoToastDismissStartedAt = nowProvider()
            let dismissItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.hasScheduledUndoDismiss = false
                    self?.hideUndoToast(animated: true)
                }
            }
            hasScheduledUndoDismiss = true
            undoToastWorkItem.replace(with: dismissItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + resumeDur, execute: dismissItem)
        }
    }

    private func hideUndoToast(animated: Bool) {
        hasScheduledUndoDismiss = false
        undoToastDismissStartedAt = nil
        undoToastWorkItem.cancel()
        undoToastButton.isEnabled = false
        undoToastCustomAction = nil
        undoToastMaskedMessage = nil
        undoToastLabel.stringValue = ""
        guard !undoToastBar.isHidden else { return }
        if !animated || MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            undoToastBar.alphaValue = 0
            undoToastBar.isHidden = true
            undoToastButton.setLeadingSymbol("arrow.uturn.backward", animated: false)
            undoToastButton.setTitle("실행 취소", toolTip: "방금 확인 처리한 카드 복원")
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            undoToastBar.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                if self?.undoToastBar.alphaValue == 0 {
                    self?.undoToastBar.isHidden = true
                    self?.undoToastButton.setLeadingSymbol("arrow.uturn.backward", animated: false)
                    self?.undoToastButton.setTitle("실행 취소", toolTip: "방금 확인 처리한 카드 복원")
                }
            }
        })
    }

    private func handleUndoToastTap() {
        guard undoToastButton.isEnabled else { return }
        let custom = undoToastCustomAction
        hideUndoToast(animated: false)
        custom?()
    }

    private func updateAmbientP1Edge() {
        let hasMention = snapshot.cards.contains { $0.highestPriority == .mention }
        let hasDM = !hasMention && snapshot.cards.contains { $0.highestPriority == .dm }
        guard hasMention || hasDM else {
            ambientP1EdgeView.layer?.removeAnimation(forKey: "ambientBreathing")
            ambientP1EdgeView.isHidden = true
            lastAmbientP1Signature = nil
            return
        }
        let edgeColor: NSColor = hasMention ? .systemOrange : .systemBlue
        ambientP1EdgeView.layer?.backgroundColor = edgeColor.cgColor
        ambientP1EdgeView.isHidden = false

        let p1Ids = snapshot.cards
            .filter { $0.highestPriority.isHighPriority }
            .map { $0.id.uuidString }
            .joined(separator: ",")
        let signature = "\(hasMention ? "m" : "d"):\(p1Ids)"

        let motionInput = motionInputProvider()
        let shouldAnimate = !cardAnimationsPaused && !MotionPolicy.shouldReduceMotion(input: motionInput)
        if shouldAnimate {
            ambientP1EdgeView.alphaValue = 1.0
            if lastAmbientP1Signature != signature {
                lastAmbientP1Signature = signature
                ambientP1EdgeView.layer?.removeAnimation(forKey: "ambientBreathing")
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.45
                anim.toValue = 0.92
                anim.duration = 2.4
                anim.autoreverses = true
                anim.repeatCount = 3
                anim.isRemovedOnCompletion = true
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ambientP1EdgeView.layer?.add(anim, forKey: "ambientBreathing")
            }
        } else {
            ambientP1EdgeView.layer?.removeAnimation(forKey: "ambientBreathing")
            ambientP1EdgeView.alphaValue = motionInput.increaseContrast ? 1.0 : 0.85
            lastAmbientP1Signature = signature
        }
    }

    private func wireHeaderCallbacks() {
        headerView.onHideBoard = { [weak self] in self?.onHideBoard?() }
        headerView.onDisplayButtonTapped = { [weak self] anchor in self?.showDisplayMenu(from: anchor) }
        headerView.onOpenSettingsMenu = { [weak self] anchor in self?.onOpenSettingsMenu?(anchor) }
        headerView.onOpenMessenger = { [weak self] in self?.onOpenMessenger?() }
        headerView.onTogglePause = { [weak self] in self?.onTogglePause?() }
        headerView.onPauseDuration = { [weak self] mins in self?.onPauseDuration?(mins) }
        headerView.onTogglePrivacyMode = { [weak self] in self?.onTogglePrivacyMode?() }
        headerView.onResetFilterToAll = { [weak self] in self?.onResetFilterToAll?() }
        headerView.onCycleFilterMode = { [weak self] in self?.onCycleFilterMode?() }
        headerView.onUndoDismissed = { [weak self] in
            guard let self, let target = self.headerRecoveryTarget else { return }
            switch target {
            case .dismissed:
                self.onUndoDismissed?()
            case .recent(let id):
                self.onRecallNotification?(id)
            }
        }
        headerView.onClearAll = { [weak self] includePinned in
            guard let self else { return }
            let cards = self.snapshot.cards
            let count = includePinned ? cards.count : cards.count(where: { !$0.isPinned })
            guard count > 0 else { return }
            let toastMsg = count < cards.count
                ? "고정 제외 \(count)개 대화방을 확인 처리했습니다"
                : "대화방 \(count)개를 확인 처리했습니다"
            self.dismissWithUndoToast(message: toastMsg) { self.onClearAll?(includePinned) }
        }
        headerView.onJumpToHighPriority = { [weak self] in
            self?.jumpToFirstHighPriorityCard()
        }
        headerView.onWakeSnoozedCard = { [weak self] id in self?.onWakeSnoozedCard?(id) }
        headerView.onWakeAllSnoozed = { [weak self] in self?.onWakeAllSnoozed?() }
    }

    private func showDisplayMenu(from anchor: NSView) {
        buildDisplayMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchor)
        headerView.syncControlsHoverFromCursor()
    }

    private func buildDisplayMenu() -> NSMenu {
        let menu = NSMenu()
        let displays = displaysProvider()
        let activeDisplay = ScreenMatcher.resolveTargetDisplay(for: settings, in: displays)
        for display in displays {
            let name = ScreenBridge.selectionName(for: display, among: displays)
            let w = Int(display.frame.width)
            let h = Int(display.frame.height)
            let mainTag = display.isPrimary ? " · 주 모니터" : ""
            let item = NSMenuItem(
                title: "\(name) (\(w)×\(h)\(mainTag))",
                action: #selector(boardDisplaySelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = display
            item.state = (activeDisplay == display) ? .on : .off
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

        menu.addItem(.separator())
        let fullItem = NSMenuItem(
            title: BoardPlacement.fullScreen.displayTitle,
            action: #selector(boardPlacementFullScreenTapped),
            keyEquivalent: ""
        )
        fullItem.target = self
        fullItem.state = (placement == .fullScreen) ? .on : .off
        menu.addItem(fullItem)

        let windowItem = NSMenuItem(
            title: BoardPlacement.window.displayTitle,
            action: #selector(boardPlacementWindowTapped),
            keyEquivalent: ""
        )
        windowItem.target = self
        windowItem.state = (placement == .window) ? .on : .off
        menu.addItem(windowItem)

        if placement == .window {
            menu.addItem(.separator())
            let alwaysOnTopItem = NSMenuItem(
                title: "창 모드에서 항상 위에 표시",
                action: #selector(boardWindowAlwaysOnTopTapped),
                keyEquivalent: ""
            )
            alwaysOnTopItem.target = self
            alwaysOnTopItem.state = isAlwaysOnTop ? .on : .off
            menu.addItem(alwaysOnTopItem)

            let resetItem = NSMenuItem(
                title: Self.resetWindowFrameTitle,
                action: #selector(resetWindowFrameTapped),
                keyEquivalent: ""
            )
            resetItem.target = self
            menu.addItem(resetItem)
        }
        return menu
    }

    @objc private func boardPlacementFullScreenTapped() {
        onSelectBoardPlacement?(.fullScreen)
    }

    @objc private func boardPlacementWindowTapped() {
        onSelectBoardPlacement?(.window)
    }

    @objc private func boardWindowAlwaysOnTopTapped() {
        onToggleBoardWindowAlwaysOnTop?()
    }

    @objc private func resetWindowFrameTapped() {
        onResetWindowFrame?()
    }

    @objc private func boardDisplaySelected(_ sender: NSMenuItem) {
        guard let display = sender.representedObject as? DisplayDescriptor else { return }
        onSelectDisplay?(display)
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
        let targetState: NSVisualEffectView.State = (dimStandby || settings.backdropOpacity == .solid || motionInput.reduceTransparency)
            ? .inactive
            : .active
        if backgroundEffectView?.state != targetState {
            backgroundEffectView?.state = targetState
        }

        if dimStandby {
            let oledCG = BoardColors.oledBlack.cgColor
            if backdropTintView.layer?.backgroundColor != oledCG {
                backdropTintView.layer?.backgroundColor = oledCG
            }
            let keepHeaderBright = !snapshot.snoozedCards.isEmpty || snapshot.connectionStatus.needsAttention
            let dimAlpha: CGFloat = motionInput.increaseContrast ? 0.86 : 0.52
            let targetAlpha: CGFloat = (isHeaderHovered || keepHeaderBright) ? 1.0 : dimAlpha
            applyHeaderAlpha(targetAlpha)
        } else {
            let targetColor = BoardColors.backdrop(
                opacity: settings.backdropOpacity,
                reduceTransparency: motionInput.reduceTransparency
            ).cgColor
            if backdropTintView.layer?.backgroundColor != targetColor {
                backdropTintView.layer?.backgroundColor = targetColor
            }
            applyHeaderAlpha(1.0)
        }
    }

    private func applyHeaderAlpha(_ targetAlpha: CGFloat) {
        guard abs(headerView.alphaValue - targetAlpha) >= 0.001 else { return }
        if MotionPolicy.shouldReduceMotion(input: motionInputProvider()) || !isVisible {
            headerView.alphaValue = targetAlpha
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            headerView.animator().alphaValue = targetAlpha
        }
    }

    private func rebuildCanvas(
        highlightedCardId: UUID?, pulseHighPriority: Bool, motionInput: AccessibilityMotionInput? = nil
    ) {
        let highlightedCardId = highlightedCardId ?? deferredCanvasUpdate?.highlightedCardId
        let pulseHighPriority = pulseHighPriority || deferredCanvasUpdate?.pulseHighPriority == true
        // Keep the latest snapshot, but do not reflow the cards until the resize ends.
        // Masking private content cannot wait for mouse-up.
        if case .resize? = windowInteraction?.kind, !settings.masksNotificationContent || canvasMasksPrivateContent {
            deferredCanvasUpdate = (highlightedCardId, pulseHighPriority)
            // An appearance refresh must still apply Reduce Motion to existing cards immediately.
            if let motionInput {
                for cardView in cardViews {
                    cardView.syncAnimations(motionInput: motionInput)
                }
            }
            return
        }
        deferredCanvasUpdate = nil
        canvasMasksPrivateContent = settings.masksNotificationContent
        if let sv = activeScrollView {
            savedScrollY = sv.contentView.bounds.origin.y
        }

        let totalSize = frame.size
        let pad = Self.outerPadding
        let gap = Self.cardGap
        let canvasW = max(200, totalSize.width - pad * 2)
        let canvasH = max(160, totalSize.height - BoardHeaderView.preferredHeight - pad * 2)

        let now = nowProvider()
        let motionInput = motionInput ?? motionInputProvider()

        if snapshot.cards.isEmpty {
            let viewState = presenter.buildViewState(
                snapshot: snapshot,
                settings: settings,
                boardWidth: Double(totalSize.width),
                now: now,
                calendar: calendar,
                motionInput: motionInput
            )
            savedScrollY = 0
            isUserLiveScrolling = false
            scrollObserverBox.clear()
            activeScrollView = nil
            flatCanvasView = nil
            gridDocView = nil
            botTickerView = nil
            cardViewsById.removeAll()
            cardViews.removeAll()

            if let existingStandby = standbyView {
                for sub in canvasContainer.subviews where sub !== existingStandby {
                    sub.removeFromSuperview()
                }
                existingStandby.configure(
                    connectionStatus: snapshot.connectionStatus,
                    snoozedCards: snapshot.snoozedCards,
                    settings: settings,
                    dailySummary: viewState.standbyDailySummary,
                    isDimStandby: viewState.isDimStandby,
                    pixelShiftOffset: viewState.pixelShiftOffset,
                    motionInput: motionInput,
                    now: now,
                    calendar: calendar
                )
            } else {
                for sub in canvasContainer.subviews {
                    sub.removeFromSuperview()
                }
                let standby = BoardStandbyView(
                    connectionStatus: snapshot.connectionStatus,
                    snoozedCards: snapshot.snoozedCards,
                    settings: settings,
                    dailySummary: viewState.standbyDailySummary,
                    isDimStandby: viewState.isDimStandby,
                    pixelShiftOffset: viewState.pixelShiftOffset,
                    motionInput: motionInput,
                    now: now,
                    calendar: calendar,
                    onOpenMessenger: { [weak self] in self?.onOpenMessenger?() },
                    onTogglePause: { [weak self] in self?.onTogglePause?() },
                    onWakeAllSnoozed: { [weak self] in self?.onWakeAllSnoozed?() },
                    onResetFilterToAll: { [weak self] in self?.onResetFilterToAll?() }
                )
                canvasContainer.addSubview(standby)
                NSLayoutConstraint.activate([
                    standby.leadingAnchor.constraint(equalTo: canvasContainer.leadingAnchor),
                    standby.trailingAnchor.constraint(equalTo: canvasContainer.trailingAnchor),
                    standby.topAnchor.constraint(equalTo: canvasContainer.topAnchor),
                    standby.bottomAnchor.constraint(equalTo: canvasContainer.bottomAnchor),
                ])
                standbyView = standby
                standbyViewRebuildCountForTesting += 1
            }
            undoToastBottomConstraint?.constant = -24
            updateBackdropForCurrentState()
            return
        }

        standbyView?.removeFromSuperview()
        standbyView = nil
        updateBackdropForCurrentState()

        let mainCards = snapshot.cards.filter { !Self.belongsInBotTicker($0) }
        let botCards = snapshot.cards.filter(Self.belongsInBotTicker)

        let displayCards: [ChannelCard]
        let upperCanvasY: CGFloat
        let upperCanvasH: CGFloat

        if !mainCards.isEmpty && !botCards.isEmpty {
            let tickerH: CGFloat = ceil(38 * CGFloat(settings.fontScaleMultiplier))
            let tickerGap: CGFloat = 10
            let tickerFrame = NSRect(x: pad, y: pad, width: canvasW, height: tickerH)
            if let existingTicker = botTickerView {
                existingTicker.configure(
                    frame: tickerFrame,
                    botCards: botCards,
                    fontMultiplier: settings.fontScaleMultiplier,
                    privacyModeEnabled: settings.masksNotificationContent,
                    motionInput: motionInput,
                    onActivate: { [weak self] anchor in
                        self?.showBotTickerMenu(from: anchor, botCards: botCards)
                    },
                    onDismissAll: { [weak self] in
                        self?.dismissBotCardsWithUndoToast(message: "봇 알림을 확인 처리했습니다")
                    }
                )
            } else {
                let ticker = BotTickerBarView(
                    frame: tickerFrame,
                    botCards: botCards,
                    fontMultiplier: settings.fontScaleMultiplier,
                    privacyModeEnabled: settings.masksNotificationContent,
                    motionInput: motionInput,
                    onActivate: { [weak self] anchor in
                        self?.showBotTickerMenu(from: anchor, botCards: botCards)
                    },
                    onDismissAll: { [weak self] in
                        self?.dismissBotCardsWithUndoToast(message: "봇 알림을 확인 처리했습니다")
                    }
                )
                botTickerView = ticker
                canvasContainer.addSubview(ticker)
            }

            displayCards = mainCards
            upperCanvasY = pad + tickerH + tickerGap
            upperCanvasH = max(140, canvasH - tickerH - tickerGap)
            undoToastBottomConstraint?.constant = -(tickerH + pad + 14)
        } else {
            botTickerView?.removeFromSuperview()
            botTickerView = nil
            displayCards = snapshot.cards
            upperCanvasY = pad
            upperCanvasH = canvasH
            undoToastBottomConstraint?.constant = -24
        }

        let count = displayCards.count
        let effectiveCanvasW: CGFloat
        if count <= 2 && canvasW > 1760 {
            effectiveCanvasW = 1760
        } else if count <= 3 && canvasW > 2240 {
            effectiveCanvasW = 2240
        } else {
            effectiveCanvasW = canvasW
        }

        let specs = computeCardSpecs(count: count, width: effectiveCanvasW, height: upperCanvasH, gap: gap)
        let minFlatHeight = specs.map(\.0.height).min() ?? upperCanvasH
        let readableFlatMinimum = ceil(125 * CGFloat(settings.fontScaleMultiplier))
        if count >= 7 || minFlatHeight < readableFlatMinimum {
            flatCanvasView?.removeFromSuperview()
            flatCanvasView = nil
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
        isUserLiveScrolling = false
        scrollObserverBox.clear()
        activeScrollView?.removeFromSuperview()
        activeScrollView = nil
        gridDocView = nil

        let effectivePad = pad + floor((canvasW - effectiveCanvasW) / 2.0)
        let flatRect = NSRect(x: effectivePad, y: upperCanvasY, width: effectiveCanvasW, height: upperCanvasH)
        let flippedCanvas: FlippedView
        if let existingFlat = flatCanvasView {
            existingFlat.frame = flatRect
            flippedCanvas = existingFlat
        } else {
            let created = FlippedView(frame: flatRect)
            canvasContainer.addSubview(created)
            flatCanvasView = created
            flippedCanvas = created
        }

        let items: [(card: ChannelCard, rect: NSRect, scale: CardScale, isDense: Bool)] = zip(displayCards, specs).map { card, spec in
            (card: card, rect: spec.0, scale: spec.1, isDense: false)
        }
        reconcileCardViews(
            items: items,
            in: flippedCanvas,
            highlightedCardId: highlightedCardId,
            pulseHighPriority: pulseHighPriority
        )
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
        let scrollRect = NSRect(x: canvasX, y: canvasY, width: canvasW, height: canvasH)
        let scrollView: NSScrollView
        let docView: FlippedView
        if let existingSV = activeScrollView, let existingDoc = gridDocView {
            existingSV.frame = scrollRect
            scrollView = existingSV
            docView = existingDoc
        } else {
            let sv = NSScrollView(frame: scrollRect)
            sv.drawsBackground = false
            sv.hasVerticalScroller = true
            sv.hasHorizontalScroller = false
            sv.autohidesScrollers = true
            sv.borderType = .noBorder
            let dv = FlippedView(frame: NSRect(x: 0, y: 0, width: canvasW, height: canvasH))
            sv.documentView = dv
            canvasContainer.addSubview(sv)
            activeScrollView = sv
            gridDocView = dv
            scrollView = sv
            docView = dv

            let startToken = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: sv,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isUserLiveScrolling = true
                }
            }
            let endToken = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: sv,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isUserLiveScrolling = false
                    self?.savedScrollY = sv.contentView.bounds.origin.y
                }
            }
            scrollObserverBox.replace(with: [startToken, endToken])
        }

        let contentW = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : canvasW
        let cols: Int
        if contentW < 700 {
            cols = 1
        } else if contentW < 1080 {
            cols = 2
        } else if contentW < 2200 {
            cols = 3
        } else {
            cols = min(6, max(4, Int(floor((contentW + gap) / 556))))
        }
        let cardW = floor((contentW - gap * CGFloat(cols - 1)) / CGFloat(cols))
        let baseCardH: CGFloat = ceil(186 * CGFloat(settings.fontScaleMultiplier))
        let expandedCardH: CGFloat = ceil(300 * CGFloat(settings.fontScaleMultiplier))
        let rows = Int(ceil(Double(displayCards.count) / Double(cols)))

        var rowHeights: [CGFloat] = []
        rowHeights.reserveCapacity(rows)
        var rowYOffsets: [CGFloat] = []
        rowYOffsets.reserveCapacity(rows)
        var cursorY: CGFloat = 0
        for r in 0..<rows {
            rowYOffsets.append(cursorY)
            let startIdx = r * cols
            let endIdx = min(displayCards.count, startIdx + cols)
            let hasExpanded = displayCards[startIdx..<endIdx].contains { expandedCardIds.contains($0.id) }
            let rH = hasExpanded ? expandedCardH : baseCardH
            rowHeights.append(rH)
            cursorY += rH + gap
        }
        let docH = max(canvasH, rows > 0 ? cursorY - gap : canvasH)
        docView.frame = NSRect(x: 0, y: 0, width: contentW, height: docH)

        var items: [(card: ChannelCard, rect: NSRect, scale: CardScale, isDense: Bool)] = []
        items.reserveCapacity(displayCards.count)
        var highlightedRect: NSRect?
        for (idx, card) in displayCards.enumerated() {
            let row = idx / cols
            let col = idx % cols
            let x = CGFloat(col) * (cardW + gap)
            let y = rowYOffsets[row]
            let rect = NSRect(x: x, y: y, width: cardW, height: rowHeights[row])
            if highlightedCardId == card.id {
                highlightedRect = rect
            }
            items.append((card: card, rect: rect, scale: .compact, isDense: true))
        }

        reconcileCardViews(
            items: items,
            in: docView,
            highlightedCardId: highlightedCardId,
            pulseHighPriority: pulseHighPriority
        )

        if !isUserLiveScrolling {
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
            let currentY = scrollView.contentView.bounds.origin.y
            if abs(currentY - targetY) >= 0.5 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
    }

    private func reconcileCardViews(
        items: [(card: ChannelCard, rect: NSRect, scale: CardScale, isDense: Bool)],
        in container: NSView,
        highlightedCardId: UUID?,
        pulseHighPriority: Bool
    ) {
        let nextIds = Set(items.map(\.card.id))
        for (id, existing) in cardViewsById where !nextIds.contains(id) {
            cardViewsById.removeValue(forKey: id)
            existing.removeFromSuperview()
        }

        let mentionRule = MentionRule(
            keywords: settings.mentionKeywords,
            includeChannelMention: settings.includeChannelMention
        )
        var orderedViews: [BoardCardView] = []
        orderedViews.reserveCapacity(items.count)
        let animationsPaused = cardAnimationsPaused

        for item in items {
            let card = item.card
            let cardId = card.id
            let isTarget = (highlightedCardId == cardId)
            let toggleExpandHandler: () -> Void = { [weak self] in
                guard let self else { return }
                if self.expandedCardIds.contains(cardId) {
                    self.expandedCardIds.remove(cardId)
                } else {
                    self.expandedCardIds.insert(cardId)
                }
                self.rebuildCanvas(highlightedCardId: nil, pulseHighPriority: false)
            }

            let cardView: BoardCardView
            if let existing = cardViewsById[cardId] {
                let wasSameSuperview = (existing.superview === container)
                if !wasSameSuperview {
                    container.addSubview(existing)
                }
                let previousFrame = existing.frame
                let shouldAnimateOriginMove = wasSameSuperview
                    && !animationsPaused
                    && previousFrame.origin != item.rect.origin
                    && previousFrame.size == item.rect.size
                    && !MotionPolicy.shouldReduceMotion(input: motionInputProvider())
                    && isVisible
                existing.configure(
                    frame: shouldAnimateOriginMove ? previousFrame : item.rect,
                    card: card,
                    isHighlighted: isTarget,
                    scale: item.scale,
                    isDense: item.isDense,
                    isExpanded: expandedCardIds.contains(cardId),
                    fontMultiplier: settings.fontScaleMultiplier,
                    useDeepLinkOnCardClick: settings.useDeepLinkOnCardClick,
                    privacyModeEnabled: settings.masksNotificationContent,
                    mentionMatcher: mentionMatcher,
                    mentionRule: mentionRule,
                    onToggleExpand: toggleExpandHandler
                )
                if shouldAnimateOriginMove {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.16
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        existing.animator().frame = item.rect
                    }
                }
                cardView = existing
            } else {
                cardView = makeCardView(
                    frame: item.rect,
                    card: card,
                    isHighlighted: isTarget,
                    scale: item.scale,
                    isDense: item.isDense,
                    animationsPaused: animationsPaused,
                    onToggleExpand: toggleExpandHandler
                )
                cardViewsById[cardId] = cardView
                container.addSubview(cardView)
            }

            cardView.resolveRoomMuteTarget = resolveRoomMuteTarget
            orderedViews.append(cardView)
            if isTarget && !animationsPaused {
                animateCardEntrance(cardView)
                if pulseHighPriority {
                    cardView.triggerBorderPulse()
                }
            }
        }
        cardViews = orderedViews
    }

    // MARK: - Bot Ticker Menu

    private struct BotTickerOpenSelection {
        let cardId: UUID
        let opening: CardRoomOpening
    }

    private struct BotTickerLink: Equatable {
        let cardId: UUID
        let messageId: UUID
        let url: URL

        init?(card: ChannelCard) {
            for message in card.messages {
                if let url = message.attachment?.validLinkURL {
                    self.cardId = card.id
                    self.messageId = message.id
                    self.url = url
                    return
                }
            }
            return nil
        }
    }

    private struct BotTickerRuleSelection {
        let cardId: UUID
        let rule: RoomRuleSelection
    }

    private nonisolated static func belongsInBotTicker(_ card: ChannelCard) -> Bool {
        !card.isPinned && card.highestPriority == .bot
    }

    private func activeBotTickerCard(id: UUID) -> ChannelCard? {
        // The menu can outlive a render, including when the whole ticker disappears.
        guard let card = snapshot.cards.first(where: { $0.id == id }), Self.belongsInBotTicker(card),
              snapshot.cards.contains(where: { !Self.belongsInBotTicker($0) }) else { return nil }
        return card
    }

    private func activeBotTickerRowID(_ sender: NSMenuItem) -> UUID? {
        guard let value = sender.representedObject as? String, let id = UUID(uuidString: value),
              activeBotTickerCard(id: id) != nil else { return nil }
        return id
    }

    private func botTickerOpening(for id: UUID) -> CardRoomOpening {
        cardRoomOpening?(id) ?? CardRoomOpening(click: false, optionClick: false)
    }

    public func buildBotTickerMenu(for botCards: [ChannelCard]) -> NSMenu {
        let menu = NSMenu()
        for card in botCards {
            let displayTitle = ConversationLabel.title(card.title, thread: card.thread, masked: settings.masksNotificationContent)
            let snippet: String
            if settings.masksNotificationContent {
                snippet = ""
            } else {
                let latest = card.messages.first
                let rawSnippet = (latest?.leadingText ?? "")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                snippet = rawSnippet.isEmpty ? "" : " — \(String(rawSnippet.prefix(34)))"
            }
            let itemTitle = "[\(displayTitle)] (\(card.totalMessageCount)건)\(snippet)"

            let item = NSMenuItem(title: itemTitle, action: #selector(botTickerOpenCard(_:)), keyEquivalent: "")
            item.target = self
            let opening = botTickerOpening(for: card.id)
            item.representedObject = BotTickerOpenSelection(cardId: card.id, opening: opening)
            let opensRoom = opening.click
            let optionOpensRoom = opening.optionClick
            let hint = opensRoom ? "클릭하여 해당 대화방 열기" : "클릭하여 Dooray 메신저 열기"
            if opensRoom == optionOpensRoom {
                item.toolTip = hint
            } else {
                let optionHint = optionOpensRoom ? "대화방 딥링크 이동" : "재로딩 없이 메신저 열기"
                item.toolTip = "\(hint) (⌥클릭: \(optionHint))"
            }
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let manageRoot = NSMenuItem(title: "개별 관리 (고정 · 링크 · 숨기기 · 닫기)", action: nil, keyEquivalent: "")
        let manageSub = NSMenu()
        for card in botCards {
            let displayTitle = ConversationLabel.title(card.title, thread: card.thread, masked: settings.masksNotificationContent)
            let subRoot = NSMenuItem(title: "[\(displayTitle)] (\(card.totalMessageCount)건)", action: nil, keyEquivalent: "")
            let sub = NSMenu()

            let pinSub = NSMenuItem(title: "상단 고정", action: #selector(botTickerPinCard(_:)), keyEquivalent: "")
            pinSub.target = self
            pinSub.representedObject = card.id.uuidString
            if let img = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil) {
                pinSub.image = img
            }
            sub.addItem(pinSub)

            if let link = BotTickerLink(card: card) {
                let linkSub = NSMenuItem(title: "첨부 링크 열기", action: #selector(botTickerOpenAttachmentLink(_:)), keyEquivalent: "")
                linkSub.target = self
                linkSub.representedObject = link
                if let img = NSImage(systemSymbolName: "link", accessibilityDescription: nil) {
                    linkSub.image = img
                }
                sub.addItem(linkSub)
            }

            if let item = card.messages.first, let rule = RoomRuleSelection(for: item, using: resolveRoomMuteTarget) {
                let selection = BotTickerRuleSelection(cardId: card.id, rule: rule)
                if onChannelMute != nil {
                    let mute = NSMenuItem(title: RoomRuleSelection.muteTitle(isThread: card.isThread),
                                          action: #selector(botTickerMuteChannel(_:)), keyEquivalent: "")
                    mute.target = self
                    mute.representedObject = selection
                    mute.image = NSImage(systemSymbolName: "bell.slash.fill", accessibilityDescription: nil)
                    sub.addItem(mute)
                }
                if onToggleVIPChannel != nil {
                    let vip = NSMenuItem(title: VIPActionLabel.title(for: item, settings: settings),
                                         action: #selector(botTickerToggleVIP(_:)), keyEquivalent: "")
                    vip.target = self
                    vip.representedObject = selection
                    sub.addItem(vip)
                }
            }

            let dismissSub = NSMenuItem(title: "이 알림 닫기", action: #selector(botTickerDismissCard(_:)), keyEquivalent: "")
            dismissSub.target = self
            dismissSub.representedObject = card.id.uuidString
            if let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) {
                dismissSub.image = img
            }
            sub.addItem(dismissSub)

            subRoot.submenu = sub
            manageSub.addItem(subRoot)
        }
        manageRoot.submenu = manageSub
        menu.addItem(manageRoot)

        let clearAll = NSMenuItem(title: "봇/뉴스 알림 모두 비우기", action: #selector(botTickerDismissAll), keyEquivalent: "")
        if let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) {
            clearAll.image = img
        }
        clearAll.target = self
        menu.addItem(clearAll)
        return menu
    }

    private func showBotTickerMenu(from anchor: NSView, botCards: [ChannelCard]) {
        let menu = buildBotTickerMenu(for: botCards)
        let desiredY = anchor.bounds.height + 6 + menu.size.height
        let maxY = max(anchor.bounds.height + 6, frame.height - BoardHeaderView.preferredHeight - 24)
        if !settings.masksNotificationContent { openUnmaskedBotTickerMenu = menu }
        menu.popUp(positioning: nil, at: NSPoint(x: 12, y: min(desiredY, maxY)), in: anchor)
        openUnmaskedBotTickerMenu = nil
        botTickerView?.syncHoverFromCursor()
    }

    @objc private func botTickerOpenCard(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? BotTickerOpenSelection,
              activeBotTickerCard(id: selection.cardId) != nil else { return }
        let optionPressed = botTickerOptionPressed()
        guard selection.opening.matches(botTickerOpening(for: selection.cardId),
                                        optionPressed: optionPressed) else { return }
        onCardActivate?(selection.cardId, optionPressed)
    }

    @objc private func botTickerPinCard(_ sender: NSMenuItem) {
        guard let id = activeBotTickerRowID(sender) else { return }
        onCardTogglePin?(id)
    }

    @objc private func botTickerOpenAttachmentLink(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? BotTickerLink,
              let card = activeBotTickerCard(id: link.cardId),
              BotTickerLink(card: card) == link else { return }
        onCardOpenLink?(link.cardId, link.url)
    }

    private func botTickerRoomRule(_ sender: NSMenuItem) -> (RoomMuteTarget, DoorayNotification)? {
        guard let selection = sender.representedObject as? BotTickerRuleSelection,
              let item = activeBotTickerCard(id: selection.cardId)?.messages.first,
              let target = selection.rule.validatedTarget(for: item, using: resolveRoomMuteTarget) else { return nil }
        return (target, item)
    }

    @objc private func botTickerMuteChannel(_ sender: NSMenuItem) {
        guard let (target, _) = botTickerRoomRule(sender) else { return }
        onChannelMute?(target)
    }

    @objc private func botTickerToggleVIP(_ sender: NSMenuItem) {
        guard let (target, item) = botTickerRoomRule(sender),
              VIPActionLabel.title(for: item, settings: settings) == sender.title else { return }
        onToggleVIPChannel?(target)
    }

    @objc private func botTickerDismissCard(_ sender: NSMenuItem) {
        guard let id = activeBotTickerRowID(sender) else { return }
        showUndoToast(message: "봇 알림을 확인 처리했습니다", customAction: { [weak self] in
            self?.onRestoreDismissedCard?(id)
        })
        onCardDismiss?(id)
    }

    @objc private func botTickerDismissAll() {
        dismissBotCardsWithUndoToast(message: "봇/뉴스 알림을 모두 비웠습니다")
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
                if width < 700 {
                    let rowH = floor((height - gap * 4.0) / 5.0)
                    let lastH = height - (rowH * 4.0 + gap * 4.0)
                    return (0..<5).map { idx in
                        NSRect(x: 0, y: CGFloat(idx) * (rowH + gap), width: width, height: idx == 4 ? lastH : rowH)
                    }.map { ($0, .compact) }
                }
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
                if width < 700 {
                    let rowH = floor((height - gap * 5.0) / 6.0)
                    let lastH = height - (rowH * 5.0 + gap * 5.0)
                    return (0..<6).map { idx in
                        NSRect(x: 0, y: CGFloat(idx) * (rowH + gap), width: width, height: idx == 5 ? lastH : rowH)
                    }.map { ($0, .compact) }
                }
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

    private func muteCardRoom(_ cardId: UUID, target: RoomMuteTarget, duration: TimeInterval? = nil) {
        guard let card = snapshot.cards.first(where: { $0.id == cardId }) else { return }
        let temporarily = duration != nil
        showRoomUndoToast(
            title: card.title,
            thread: card.thread,
            action: temporarily ? "일시 알림 끄기 적용됨" : "숨김 처리했습니다",
            buttonToolTip: temporarily ? "일시 알림 끄기 해제" : "숨김 해제하고 대화방 다시 표시",
            duration: 3.5,
            customAction: { [weak self] in
                if temporarily { self?.onChannelUnmuteTemporary?(target) }
                else { self?.onChannelUnmute?(target) }
            }
        )
        if let duration { onChannelMuteTemporarily?(target, duration) }
        else { onChannelMute?(target) }
    }

    private func makeCardView(
        frame: NSRect,
        card: ChannelCard,
        isHighlighted: Bool,
        scale: CardScale,
        isDense: Bool,
        animationsPaused: Bool,
        onToggleExpand: @escaping () -> Void
    ) -> BoardCardView {
        let cardId = card.id
        let roomTitle = card.title
        let roomThread = card.thread
        let mentionRule = MentionRule(
            keywords: settings.mentionKeywords,
            includeChannelMention: settings.includeChannelMention
        )
        let view = BoardCardView(
            frame: frame,
            card: card,
            isHighlighted: isHighlighted,
            scale: scale,
            isDense: isDense,
            isExpanded: expandedCardIds.contains(cardId),
            animationsPaused: animationsPaused,
            fontMultiplier: settings.fontScaleMultiplier,
            useDeepLinkOnCardClick: settings.useDeepLinkOnCardClick,
            privacyModeEnabled: settings.masksNotificationContent,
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
                guard let self else { return }
                let current = self.snapshot.cards.first { $0.id == cardId }
                self.showRoomUndoToast(
                    title: current?.title ?? roomTitle,
                    thread: current == nil ? roomThread : current?.thread,
                    action: "확인 처리했습니다",
                    customAction: { [weak self] in
                        self?.onRestoreDismissedCard?(cardId)
                    }
                )
                self.onCardDismiss?(cardId)
            },
            onMute: { [weak self] target in self?.muteCardRoom(cardId, target: target) },
            onMuteTemporarily: { [weak self] target, duration in
                self?.muteCardRoom(cardId, target: target, duration: duration)
            },
            onTogglePin: { [weak self] in
                self?.onCardTogglePin?(cardId)
            },
            onToggleVIP: onToggleVIPChannel == nil ? nil : { [weak self] target in
                self?.onToggleVIPChannel?(target)
            },
            onSnooze: { [weak self] schedule in
                guard let self else { return }
                let now = self.nowProvider()
                guard let wakeAt = schedule.wakeDate(relativeTo: now) else { return }
                let current = self.snapshot.cards.first { $0.id == cardId }
                let wakeText = BoardFormatters.formatWakeTime(wakeAt, relativeTo: now, calendar: self.calendar)
                self.showRoomUndoToast(
                    title: current?.title ?? roomTitle,
                    thread: current == nil ? roomThread : current?.thread,
                    action: "보류됨 (\(wakeText)에 다시 알림)",
                    buttonToolTip: "보류 취소하고 카드 즉시 복원",
                    duration: 3.5,
                    customAction: { [weak self] in
                        self?.onWakeSnoozedCard?(cardId)
                    }
                )
                self.onCardSnooze?(cardId, schedule)
            },
            onOpenAttachmentLink: { [weak self] url in
                self?.onCardOpenLink?(cardId, url)
            },
            onToggleExpand: onToggleExpand
        )
        view.roomRuleSettings = { [weak self] in self?.settings ?? SettingsSnapshot() }
        view.currentRoomRuleItem = { [weak self, weak view] in
            guard let self, let view, view.window === self,
                  self.cardViewsById[cardId] === view else { return nil }
            return self.snapshot.cards.first(where: { $0.id == cardId })?.messages.first
        }
        view.isCopyPresentationActive = { [weak self, weak view] in
            // Menu tracking can retain a view after reconciliation has removed it.
            guard let self, let view else { return false }
            return self.isVisible && view.window === self && self.cardViewsById[cardId] === view
                && !self.settings.masksNotificationContent
        }
        if let cardRoomOpening {
            view.cardRoomOpening = { cardRoomOpening(cardId) }
        }
        return view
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

    public enum CardActionForTesting {
        case mute
        case muteTemporarily(TimeInterval)
        case snooze(TimeInterval)
    }

    public func triggerCardActionForTesting(_ action: CardActionForTesting, cardId: UUID) {
        guard let cardView = cardViewsById[cardId] else { return }
        switch action {
        case .mute:
            cardView.performMuteForTesting()
        case .muteTemporarily(let duration):
            cardView.performMuteTemporarilyForTesting(duration)
        case .snooze(let duration):
            cardView.performSnoozeForTesting(duration)
        }
    }
}
