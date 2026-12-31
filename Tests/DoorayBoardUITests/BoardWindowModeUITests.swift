import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
private final class DisplaysBox {
    var displays: [DisplayDescriptor]
    init(_ displays: [DisplayDescriptor]) { self.displays = displays }
}

@MainActor
final class BoardWindowModeUITests: XCTestCase {
    private let displayA = DisplayDescriptor(
        displayId: 1,
        name: "Offscreen A",
        frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
        visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
        isPrimary: true
    )
    private let displayB = DisplayDescriptor(
        displayId: 2,
        name: "Offscreen B",
        frame: DisplayRect(x: -3720, y: -5000, width: 1920, height: 1080),
        visibleFrame: DisplayRect(x: -3720, y: -5000, width: 1920, height: 1055),
        isPrimary: false
    )
    private let fullScreenLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func boardSnapshot(cardCount: Int = 2, priority: PriorityTier = .group) -> BoardSnapshot {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cards = (0..<cardCount).map { idx in
            ChannelCard(
                channelId: "70\(idx)",
                title: "테스트방 \(idx)",
                messages: [
                    DoorayNotification(
                        title: "테스트방 \(idx)",
                        subtitle: nil,
                        body: "창 모드 본문 \(idx)",
                        priority: priority,
                        deliveredDate: now,
                        isTest: true,
                        channelId: "70\(idx)"
                    ),
                ]
            )
        }
        return BoardSnapshot(cards: cards, displayMode: .dedicatedBoard)
    }

    private func windowSettings(target: DisplayDescriptor, saved: DisplayRect? = nil) -> SettingsSnapshot {
        SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: target.name,
            targetDisplayId: target.displayId,
            targetDisplayUUID: target.uuid,
            boardPlacement: .window,
            boardWindowFrame: saved
        )
    }

    func testReduceMotionStopsInFlightSummaryShimmer() throws {
        @MainActor final class MotionPreference {
            var reduceMotion = false
        }
        let settings = windowSettings(target: displayA)
        let displays = [displayA]
        let motion = MotionPreference()
        let coordinator = OverlayCoordinator(
            displaysProvider: { displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: motion.reduceMotion) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var snapshot = boardSnapshot(cardCount: 1)
        snapshot.cards[0].isSummarizing = true
        coordinator.apply([.renderBoard(snapshot)])
        let board = try XCTUnwrap(coordinator.boardPanelForTesting)
        board.setOcclusionVisible(true)
        let view = try XCTUnwrap(board.cardViewsForTesting.first)
        XCTAssertTrue(view.hasActiveShimmerAnimationForTesting, "The pending summary should shimmer with motion allowed")

        motion.reduceMotion = true
        coordinator.refreshAppearance()
        let reducedView = try XCTUnwrap(coordinator.boardPanelForTesting?.cardViewsForTesting.first)
        XCTAssertFalse(reducedView.hasActiveShimmerAnimationForTesting, "Enabling Reduce Motion should stop the current summary shimmer")

        motion.reduceMotion = false
        coordinator.refreshAppearance()
        let restoredView = try XCTUnwrap(coordinator.boardPanelForTesting?.cardViewsForTesting.first)
        XCTAssertTrue(restoredView.hasActiveShimmerAnimationForTesting, "Disabling Reduce Motion should restore the pending summary shimmer")
    }

    func testOccludedBoardKeepsExistingAndInsertedCardsFromAnimating() throws {
        let settings = windowSettings(target: displayA)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 920, height: 640),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: false) }
        )
        defer { board.close() }

        var snapshot = boardSnapshot(cardCount: 2, priority: .mention)
        snapshot.cards[0].isSummarizing = true
        snapshot.cards[1].isSummarizing = true
        let existingCard = snapshot.cards[0]
        let insertedCard = snapshot.cards[1]
        var initial = snapshot
        initial.cards = [existingCard]
        board.update(snapshot: initial, settings: settings, highlightedCardId: existingCard.id, pulseHighPriority: true)
        let existingView = try XCTUnwrap(board.cardViewsForTesting.first)
        XCTAssertFalse(existingView.hasActiveShimmerAnimationForTesting, "A board not yet shown must begin paused")
        XCTAssertNil(existingView.layer?.animation(forKey: "priorityPulse"))

        // Exercise the real occlusion callback after synthetically exposing the board.
        board.setOcclusionVisible(true)
        XCTAssertTrue(existingView.hasActiveShimmerAnimationForTesting)
        board.jumpToFirstHighPriorityCard()
        XCTAssertNotNil(existingView.layer?.animation(forKey: "priorityPulse"))
        XCTAssertFalse(board.occlusionState.contains(.visible), "The test board is never ordered onscreen")
        board.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: board))
        XCTAssertFalse(existingView.hasActiveShimmerAnimationForTesting)
        XCTAssertNil(existingView.layer?.animation(forKey: "priorityPulse"))

        board.update(snapshot: initial, settings: settings, highlightedCardId: existingCard.id, pulseHighPriority: true)
        XCTAssertFalse(existingView.hasActiveShimmerAnimationForTesting)
        XCTAssertNil(existingView.layer?.animation(forKey: "priorityPulse"), "Refreshing a covered card must not restart a pulse")

        board.update(snapshot: snapshot, settings: settings, highlightedCardId: insertedCard.id, pulseHighPriority: true)
        XCTAssertEqual(board.cardViewsForTesting.count, 2)
        XCTAssertTrue(board.cardViewsForTesting.contains { $0 === existingView })
        let insertedView = try XCTUnwrap(board.cardViewsForTesting.first { $0 !== existingView })
        XCTAssertFalse(insertedView.hasActiveShimmerAnimationForTesting, "A new card must inherit occlusion without another notification")
        XCTAssertNil(insertedView.layer?.animation(forKey: "priorityPulse"), "An arrival must not pulse on an already covered board")

        board.setOcclusionVisible(true)
        for view in [existingView, insertedView] {
            XCTAssertTrue(view.hasActiveShimmerAnimationForTesting)
            XCTAssertNil(view.layer?.animation(forKey: "priorityPulse"), "Revealing the board must not replay old pulses")
        }
    }

    func testFullScreenAndWindowPlacementFrameLevelAndChrome() throws {
        var settings = SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: displayA.name,
            targetDisplayId: displayA.displayId
        )
        let displays = [displayA, displayB]
        let coordinator = OverlayCoordinator(
            displaysProvider: { displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(panel.frame, NSRect(displayRect: displayA.frame))
        XCTAssertEqual(panel.level, fullScreenLevel)
        XCTAssertFalse(panel.isMovable)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertTrue(panel.resizeHandleEdgesForTesting.isEmpty)
        XCTAssertFalse(panel.isWindowDragSurfaceForTesting(atWindowPoint: NSPoint(x: 10, y: panel.frame.height - 24)))

        settings.boardPlacement = .window
        coordinator.refreshBoardIfEligible()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel, "placement switches in place")
        let expectedDefault = NSRect(displayRect: BoardWindowGeometry.defaultFrame(in: displayA.visibleFrame))
        XCTAssertEqual(panel.frame, expectedDefault)
        XCTAssertEqual(panel.frame.width, 768, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, CGFloat(BoardWindowGeometry.minimumHeight), accuracy: 0.5)
        XCTAssertEqual(panel.level, .normal)
        XCTAssertTrue(panel.isMovable)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.styleMask.contains(.titled))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(Set(panel.resizeHandleEdgesForTesting), [
            .left, .right, .top, .bottom,
            [.top, .left], [.top, .right], [.bottom, .left], [.bottom, .right],
        ])

        settings.boardWindowAlwaysOnTop = true
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.isAlwaysOnTop)
        XCTAssertEqual(panel.frame, expectedDefault)

        settings.boardPlacement = .fullScreen
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, NSRect(displayRect: displayA.frame))
        XCTAssertEqual(panel.level, fullScreenLevel, "always-on-top only applies to window mode")
        XCTAssertFalse(panel.isAlwaysOnTop)
        XCTAssertFalse(panel.isMovable)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertTrue(panel.resizeHandleEdgesForTesting.isEmpty)
    }

    func testWindowDragSurfacesResizeHandlesAndCommitWithoutFightingTheDrag() throws {
        var settings = windowSettings(target: displayA)
        let box = DisplaysBox([displayA, displayB])
        var commits: [(DisplayRect, DisplayDescriptor?)] = []
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        coordinator.onBoardWindowFrameCommitted = { frame, _, movedToDisplay in commits.append((frame, movedToDisplay)) }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(commits.isEmpty, "first default placement is recomputed, not persisted")
        let size = panel.frame.size

        // Header background drags; cards and edges do not.
        XCTAssertTrue(panel.isWindowDragSurfaceForTesting(atWindowPoint: NSPoint(x: 12, y: size.height - 24)))
        let card = try XCTUnwrap(panel.cardViewsForTesting.first)
        let cardRect = card.convert(card.bounds, to: nil)
        XCTAssertFalse(panel.isWindowDragSurfaceForTesting(atWindowPoint: NSPoint(x: cardRect.midX, y: cardRect.midY)))
        XCTAssertEqual(panel.resizeEdgesForTesting(atWindowPoint: NSPoint(x: 2, y: size.height / 2)), .left)
        XCTAssertEqual(panel.resizeEdgesForTesting(atWindowPoint: NSPoint(x: size.width - 2, y: 2)), [.bottom, .right])
        XCTAssertNil(panel.resizeEdgesForTesting(atWindowPoint: NSPoint(x: cardRect.midX, y: cardRect.midY)))

        // A sub-threshold wiggle is a click, not a move.
        let start = panel.frame
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 2, y: 1))
        XCTAssertEqual(panel.frame, start)
        XCTAssertTrue(commits.isEmpty)

        // Mid-drag re-renders keep the user's position.
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 120, y: 40), finish: false)
        XCTAssertTrue(panel.isWindowInteractionActive)
        let dragged = start.offsetBy(dx: 120, dy: 40)
        XCTAssertEqual(panel.frame, dragged)
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, dragged)
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits.last?.0, DisplayRect(nsRect: dragged))
        XCTAssertNil(commits.last?.1, "still on the target display")

        // Retargeting takes precedence even if the original display shrank during the drag.
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 1400, y: 0), finish: false)
        let onB = dragged.offsetBy(dx: 1400, dy: 0)
        let smallerArea = DisplayRect(x: -5000, y: -5000, width: 1000, height: 500)
        box.displays = [
            DisplayDescriptor(
                displayId: displayA.displayId, name: displayA.name,
                frame: smallerArea, visibleFrame: smallerArea, isPrimary: true
            ),
            displayB,
        ]
        coordinator.relayoutIfNeeded()
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(panel.frame, onB)
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.last?.1?.displayId, displayB.displayId)
        box.displays = [displayA, displayB]
        settings.targetDisplayName = displayB.name
        settings.targetDisplayId = displayB.displayId
        settings.boardWindowFrame = DisplayRect(nsRect: onB)
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, onB)
        XCTAssertEqual(commits.count, 2)

        // Live resize only stretches the window; the card canvas reflows once the resize ends.
        let cardWidthBefore = try XCTUnwrap(panel.cardViewsForTesting.first).frame.width
        panel.simulateWindowInteractionForTesting(resizeEdges: [.right], mouseFrom: .zero, to: NSPoint(x: 300, y: 0), finish: false)
        XCTAssertEqual(panel.frame.width, onB.width + 300)
        XCTAssertEqual(panel.frame.minX, onB.minX)
        XCTAssertEqual(try XCTUnwrap(panel.cardViewsForTesting.first).frame.width, cardWidthBefore)
        panel.finishWindowInteractionForTesting()
        XCTAssertGreaterThan(try XCTUnwrap(panel.cardViewsForTesting.first).frame.width, cardWidthBefore)
        XCTAssertEqual(commits.count, 3)

        // Resizing below the minimum stops at the minimum with the opposite edge pinned.
        let beforeShrink = panel.frame
        panel.simulateWindowInteractionForTesting(resizeEdges: [.left, .bottom], mouseFrom: .zero, to: NSPoint(x: 5000, y: 5000))
        XCTAssertEqual(panel.frame.width, CGFloat(BoardWindowGeometry.minimumWidth))
        XCTAssertEqual(panel.frame.height, CGFloat(BoardWindowGeometry.minimumHeight))
        XCTAssertEqual(panel.frame.maxX, beforeShrink.maxX)
        XCTAssertEqual(panel.frame.maxY, beforeShrink.maxY)
    }

    func testDraggingEmptyScrollableGridMovesWindowWithoutTakingCardClicks() throws {
        DedicatedBoardPanel.setBackgroundCursorEnablerForTesting { true }
        defer { DedicatedBoardPanel.setBackgroundCursorEnablerForTesting(nil) }
        let displays = [displayA]
        var settings = windowSettings(target: displayA)
        settings.boardWindowAlwaysOnTop = true
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 920, height: 640),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            displaysProvider: { displays }
        )
        defer { panel.close() }

        let snapshot = boardSnapshot(cardCount: 7)
        panel.applyPlacement(settings.boardPlacement, alwaysOnTop: settings.boardWindowAlwaysOnTop)
        panel.update(snapshot: snapshot, settings: settings)
        // AppKit dispatches the button click only after the panel is ordered, at the synthetic offscreen frame.
        panel.orderFrontRegardless()
        panel.contentView?.layoutSubtreeIfNeeded()
        let cards = panel.cardViewsForTesting
        XCTAssertEqual(cards.count, 7)
        let lastCard = try XCTUnwrap(cards.last)
        let document = try XCTUnwrap(lastCard.superview)
        let scroll = try XCTUnwrap(document.enclosingScrollView)
        let clip = scroll.contentView
        XCTAssertGreaterThan(document.bounds.height, clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        let empty = document.convert(NSPoint(x: cards[1].frame.midX, y: lastCard.frame.midY), to: nil)
        let close = try XCTUnwrap(lastCard.actionButtonsForTesting.last)
        let closePoint = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)
        let clipRect = clip.convert(clip.bounds, to: nil)
        XCTAssertTrue(clipRect.contains(empty))
        XCTAssertTrue(clipRect.contains(closePoint))
        let scrollOrigin = clip.bounds.origin

        var mouse = NSPoint.zero
        panel.windowMouseLocationForTesting = { mouse }
        var dismissed: [UUID] = []
        panel.onCardDismiss = { dismissed.append($0) }
        var commits: [NSRect] = []
        panel.onWindowFrameCommitted = { frame, wasMove in
            XCTAssertTrue(wasMove)
            commits.append(frame)
        }

        func send(_ type: NSEvent.EventType, at point: NSPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            panel.sendEvent(event)
        }

        let start = panel.frame
        try send(.leftMouseDown, at: empty)
        XCTAssertTrue(panel.isWindowInteractionActive)
        mouse = NSPoint(x: 40, y: 16)
        try send(.leftMouseDragged, at: NSPoint(x: empty.x + mouse.x, y: empty.y + mouse.y))
        let moved = start.offsetBy(dx: mouse.x, dy: mouse.y)
        XCTAssertEqual(panel.frame, moved)
        XCTAssertTrue(commits.isEmpty, "Persist only when the drag ends")
        try send(.leftMouseUp, at: empty)
        XCTAssertFalse(panel.isWindowInteractionActive)
        XCTAssertEqual(commits, [moved])
        XCTAssertEqual(clip.bounds.origin, scrollOrigin)
        XCTAssertTrue(dismissed.isEmpty, "The grid drag must not trigger the card's close action")

        try send(.leftMouseDown, at: closePoint)
        XCTAssertFalse(panel.isWindowInteractionActive)
        let frameBeforeClick = panel.frame
        let commitsBeforeClick = commits
        try send(.leftMouseUp, at: closePoint)
        XCTAssertEqual(dismissed, [try XCTUnwrap(snapshot.cards.last?.id)])
        XCTAssertEqual(panel.frame, frameBeforeClick)
        XCTAssertEqual(commits, commitsBeforeClick)
    }

    func testOutwardDragFitsSmallDisplay() throws {
        let visible = DisplayRect(x: -5000, y: -5000, width: 600, height: 400)
        let small = DisplayDescriptor(
            displayId: 3, name: "Small offscreen display", frame: visible, visibleFrame: visible, isPrimary: true
        )
        let settings = windowSettings(target: small)
        let coordinator = OverlayCoordinator(
            displaysProvider: { [small] },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in committedFrames.append(frame) }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)

        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 4, y: 0), finish: false
        )
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        XCTAssertTrue(committedFrames.isEmpty)

        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        XCTAssertEqual(committedFrames, [visible])

        panel.simulateWindowInteractionForTesting(
            resizeEdges: [.left, .bottom], mouseFrom: .zero, to: NSPoint(x: -4, y: -4), finish: false
        )
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        XCTAssertEqual(committedFrames, [visible, visible])
    }

    func testEdgeDragKeepsBoardWithinSmallDisplay() throws {
        let visible = DisplayRect(x: -5000, y: -5000, width: 600, height: 400)
        let small = DisplayDescriptor(
            displayId: 3, name: "Small offscreen display", frame: visible, visibleFrame: visible, isPrimary: true
        )
        let settings = windowSettings(target: small)
        let coordinator = OverlayCoordinator(
            displaysProvider: { [small] },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in committedFrames.append(frame) }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)

        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: -10, y: 0), finish: false
        )
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        XCTAssertTrue(committedFrames.isEmpty)

        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        XCTAssertEqual(committedFrames, [visible])

        panel.simulateWindowInteractionForTesting(
            resizeEdges: [.left, .bottom], mouseFrom: .zero, to: NSPoint(x: 10, y: 10), finish: false
        )
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), visible)
        XCTAssertEqual(committedFrames, [visible, visible])
    }

    func testWindowModeOptsIntoBackgroundCursorsOnceAndStillResizesWithoutTheSPI() throws {
        // The board never activates, so resize cursors only show once the background-cursor opt-in ran;
        // a macOS without the SPI must keep the handles working and only lose the cursor.
        var optInCalls = 0
        DedicatedBoardPanel.setBackgroundCursorEnablerForTesting {
            optInCalls += 1
            return false
        }
        defer { DedicatedBoardPanel.setBackgroundCursorEnablerForTesting(nil) }

        var settings = SettingsSnapshot(displayMode: .dedicatedBoard, targetDisplayName: displayA.name, targetDisplayId: displayA.displayId)
        let displays = [displayA]
        let coordinator = OverlayCoordinator(
            displaysProvider: { displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        XCTAssertEqual(optInCalls, 0, "full-screen placement has no resize handles and needs no opt-in")

        settings = windowSettings(target: displayA)
        coordinator.refreshBoardIfEligible()
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(optInCalls, 1, "installing the resize handles opts in")
        XCTAssertEqual(panel.resizeEdgesForTesting(atWindowPoint: NSPoint(x: 2, y: panel.frame.height / 2)), .left)

        let start = panel.frame
        panel.simulateWindowInteractionForTesting(resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 80, y: 0))
        XCTAssertEqual(panel.frame.width, start.width + 80, accuracy: 0.5)

        // Leaving and re-entering window mode reinstalls the handles without retrying a failed opt-in.
        settings.boardPlacement = .fullScreen
        coordinator.refreshBoardIfEligible()
        XCTAssertTrue(panel.resizeHandleEdgesForTesting.isEmpty)
        settings.boardPlacement = .window
        coordinator.refreshBoardIfEligible()
        XCTAssertFalse(panel.resizeHandleEdgesForTesting.isEmpty)
        XCTAssertEqual(optInCalls, 1, "the opt-in outcome is cached, even when it failed")
    }

    func testOffscreenSavedFrameAndDisplayRearrangementClampIntoTargetDisplay() throws {
        let settings = windowSettings(target: displayA, saved: DisplayRect(x: 6000, y: 6000, width: 900, height: 600))
        let box = DisplaysBox([displayA, displayB])
        var commits = 0
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        coordinator.onBoardWindowFrameCommitted = { _, _, _ in commits += 1 }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(panel.frame, NSRect(x: -4620, y: -4825, width: 900, height: 600))
        XCTAssertEqual(commits, 0, "clamping keeps the saved placement for when the screen comes back")

        // Display A is rearranged far away: the open window no longer intersects any screen.
        let movedA = DisplayDescriptor(
            displayId: displayA.displayId,
            name: displayA.name,
            frame: DisplayRect(x: -12000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -12000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )
        box.displays = [movedA]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(panel.frame, NSRect(x: -11620, y: -4825, width: 900, height: 600))
        XCTAssertEqual(commits, 0)
    }

    func testDockAreaExpansionAndReturnPreservesSavedOverhang() throws {
        let screen = displayA.frame
        func display(leftInset: Double, id: UInt32) -> DisplayDescriptor {
            DisplayDescriptor(
                displayId: id, name: displayA.name, frame: screen,
                visibleFrame: DisplayRect(x: screen.x + leftInset, y: screen.y, width: screen.width - leftInset, height: screen.height),
                isPrimary: true, uuid: "dock-display"
            )
        }

        let original = display(leftInset: 80, id: 1)
        let expanded = display(leftInset: 0, id: 2)
        let reduced = display(leftInset: 140, id: 2)
        let saved = DisplayRect(x: -5000, y: -4900, width: 900, height: 600)
        var settings = windowSettings(target: original, saved: saved)
        settings.boardWindowReferenceVisibleFrame = original.visibleFrame
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var commits = 0
        coordinator.onBoardWindowFrameCommitted = { frame, reference, _ in
            commits += 1
            settings.boardWindowFrame = frame
            settings.boardWindowReferenceVisibleFrame = reference
        }
        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertFalse(panel.occlusionState.contains(.visible))
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        box.displays = [expanded]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Returning the Dock must not fit the original overhang")
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        box.displays = [reduced]
        coordinator.relayoutIfNeeded()
        let fitted = DisplayRect(x: -4860, y: -4900, width: 900, height: 600)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "Fit when the Dock covers part of the originally visible area")
        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        coordinator.stop()
        box.displays = [expanded]
        coordinator.apply([.renderBoard(boardSnapshot())])
        let reopened = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), saved)
        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), saved, "Opening while expanded must retain the persisted reference")
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(settings.boardWindowFrame, saved)
        XCTAssertEqual(settings.boardWindowReferenceVisibleFrame, original.visibleFrame)
    }

    func testDisplayShrinkFitsBoardWithItsHeaderAboveTheScreen() throws {
        func display(height: Double, id: UInt32 = 1) -> DisplayDescriptor {
            let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: height)
            return DisplayDescriptor(
                displayId: id, name: displayA.name, frame: frame, visibleFrame: frame, isPrimary: true, uuid: "board"
            )
        }

        let original = display(height: 1440)
        let saved = DisplayRect(x: -5100, y: -4100, width: 900, height: 500)
        let settings = windowSettings(target: original, saved: saved)
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in committedFrames.append(frame) }
        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "The deliberate left overhang is allowed")
        XCTAssertFalse(panel.occlusionState.contains(.visible), "The test board is never ordered onscreen")

        box.displays = [display(height: 1410, id: 2)]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Keep the overhang when the visible portion still fits")

        box.displays = [display(height: 920, id: 3)]
        coordinator.relayoutIfNeeded()
        let fitted = DisplayRect(x: -5000, y: -4580, width: 900, height: 500)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "A 20-point overlap must not leave the header offscreen")
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "An ordinary refresh must not discard the temporary fit")

        box.displays = [display(height: 1050, id: 3)]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), DisplayRect(x: -5000, y: -4450, width: 900, height: 500))

        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Restore the exact placement, including the left overhang")
        XCTAssertTrue(committedFrames.isEmpty, "Display changes must not overwrite the saved placement")

        box.displays = [display(height: 920)]
        coordinator.relayoutIfNeeded()
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 40, y: -30))
        let dragged = DisplayRect(x: -4960, y: -4610, width: 900, height: 500)
        XCTAssertEqual(committedFrames, [dragged])

        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), dragged, "An explicit move replaces the pre-shrink placement")
        XCTAssertEqual(committedFrames, [dragged])
    }

    func testDisplayShrinkDuringSubthresholdPressFitsOnReleaseWithoutCommit() throws {
        DedicatedBoardPanel.setBackgroundCursorEnablerForTesting { false }
        defer { DedicatedBoardPanel.setBackgroundCursorEnablerForTesting(nil) }

        let saved = DisplayRect(x: -4900, y: -4730, width: 900, height: 500)
        let smallerArea = DisplayRect(x: -5000, y: -5000, width: 1280, height: 700)
        let smaller = DisplayDescriptor(
            displayId: displayA.displayId, name: displayA.name,
            frame: smallerArea, visibleFrame: smallerArea, isPrimary: true
        )
        let settings = windowSettings(target: displayA, saved: saved)
        let box = DisplaysBox([displayA])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in committedFrames.append(frame) }
        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertFalse(panel.occlusionState.contains(.visible))
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 2, y: 0), finish: false
        )
        coordinator.relayoutIfNeeded()
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "An ordinary press and release must not resize")
        XCTAssertTrue(committedFrames.isEmpty)

        let interactions: [BoardWindowGeometry.ResizeEdges?] = [.right, nil]
        for edges in interactions {
            panel.simulateWindowInteractionForTesting(
                resizeEdges: edges, mouseFrom: .zero, to: NSPoint(x: 2, y: 0), finish: false
            )
            box.displays = [smaller]
            coordinator.relayoutIfNeeded()
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Do not fit the window while the button is held")
            XCTAssertTrue(committedFrames.isEmpty)

            panel.finishWindowInteractionForTesting()
            let fitted = DisplayRect(x: -4900, y: -4800, width: 900, height: 500)
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "Fit the header on release even without a drag")
            XCTAssertTrue(committedFrames.isEmpty, "Display fitting must not be saved as a move or resize")

            box.displays = [displayA]
            coordinator.relayoutIfNeeded()
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Recover the original frame when the display grows")
            XCTAssertTrue(committedFrames.isEmpty)
        }
    }

    func testDisplayShrinkDuringResizeFitsOnReleaseAndRestoresCommittedFrame() throws {
        func display(height: Double) -> DisplayDescriptor {
            let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: height)
            return DisplayDescriptor(
                displayId: displayA.displayId, name: displayA.name, frame: frame, visibleFrame: frame, isPrimary: true
            )
        }

        let original = display(height: 1000)
        let smaller = display(height: 700)
        let saved = DisplayRect(x: -4900, y: -4600, width: 900, height: 500)
        let intended = DisplayRect(x: -4900, y: -4600, width: 950, height: 500)
        let fitted = DisplayRect(x: -4900, y: -4800, width: 950, height: 500)
        var settings = windowSettings(target: original, saved: saved)
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        var commitCount = 0
        coordinator.onBoardWindowFrameCommitted = { frame, reference, movedToDisplay in
            commitCount += 1
            settings.boardWindowFrame = frame
            settings.boardWindowReferenceVisibleFrame = reference
            XCTAssertNil(movedToDisplay, "Resizing must not select a different display")
        }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertFalse(panel.occlusionState.contains(.visible))
        panel.simulateWindowInteractionForTesting(resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 50, y: 0), finish: false)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), intended)

        box.displays = [smaller]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), intended, "Display changes must not fight a live drag")
        XCTAssertEqual(commitCount, 0)

        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "Fit the header inside the smaller display after release")
        XCTAssertEqual(commitCount, 1)
        XCTAssertEqual(settings.boardWindowFrame, intended, "Save the user's resize, not the temporary fit")
        XCTAssertEqual(settings.boardWindowReferenceVisibleFrame, original.visibleFrame)
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted)

        // Reload the persisted frame at the smaller resolution, then recover it when the display grows.
        coordinator.stop()
        coordinator.apply([.renderBoard(boardSnapshot())])
        let reopened = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), fitted)
        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), intended)
        XCTAssertEqual(commitCount, 1, "Temporary display fitting never rewrites the saved frame")
    }

    func testDisplayShrinkDuringMoveFitsOnReleaseAndRestoresCommittedFrame() throws {
        try checkDisplayShrinkDuringMove(usesDisplayOverride: false)
    }

    func testDisplayShrinkDuringMoveKeepsTemporaryDisplayOverrideUnsaved() throws {
        try checkDisplayShrinkDuringMove(usesDisplayOverride: true)
    }

    private func checkDisplayShrinkDuringMove(usesDisplayOverride: Bool) throws {
        let originalArea = DisplayRect(x: -5000, y: -5000, width: 1600, height: 1200)
        let smallerArea = DisplayRect(x: -5000, y: -5000, width: 1280, height: 700)
        let original = DisplayDescriptor(
            displayId: displayA.displayId, name: displayA.name,
            frame: originalArea, visibleFrame: originalArea, isPrimary: true
        )
        let smaller = DisplayDescriptor(
            displayId: displayA.displayId, name: displayA.name,
            frame: smallerArea, visibleFrame: smallerArea, isPrimary: true
        )
        let saved = DisplayRect(x: -4900, y: -4700, width: 900, height: 500)
        let intended = DisplayRect(x: -4880, y: -4500, width: 900, height: 500)
        let fitted = DisplayRect(x: -4880, y: -4800, width: 900, height: 500)
        var settings = windowSettings(target: original, saved: saved)
        if usesDisplayOverride { settings.cliDisplayOverride = original.name }
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }
        var commitCount = 0
        coordinator.onBoardWindowFrameCommitted = { frame, reference, movedToDisplay in
            commitCount += 1
            settings.boardWindowFrame = frame
            settings.boardWindowReferenceVisibleFrame = reference
            XCTAssertNil(movedToDisplay, "The move stays on the same display")
        }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertFalse(panel.occlusionState.contains(.visible))
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 20, y: 200), finish: false)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), intended)
        box.displays = [smaller]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), intended, "Do not fit during a live move")
        XCTAssertEqual(commitCount, 0)

        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted)
        if usesDisplayOverride {
            XCTAssertEqual(commitCount, 0)
            XCTAssertEqual(settings.boardWindowFrame, saved)
            XCTAssertNil(settings.boardWindowReferenceVisibleFrame)
            box.displays = [original]
            coordinator.relayoutIfNeeded()
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), intended, "Restore the move while the override is active")
            settings.cliDisplayOverride = nil
            coordinator.relayoutIfNeeded()
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Leaving the override returns to the saved placement")
            XCTAssertEqual(commitCount, 0)
            return
        }
        XCTAssertEqual(commitCount, 1)
        XCTAssertEqual(settings.boardWindowFrame, intended, "Save the moved frame, not the temporary fit")
        XCTAssertEqual(settings.boardWindowReferenceVisibleFrame, originalArea)
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted)

        coordinator.stop()
        coordinator.apply([.renderBoard(boardSnapshot())])
        let reopened = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), fitted)
        box.displays = [original]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), intended)
        XCTAssertEqual(commitCount, 1)

        let overhang = DisplayRect(x: -5100, y: -4900, width: 900, height: 500)
        reopened.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: -220, y: -400), finish: false)
        box.displays = [smaller]
        coordinator.relayoutIfNeeded()
        reopened.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), overhang, "Keep intentional overhang when the visible portion still fits")
        XCTAssertEqual(settings.boardWindowFrame, overhang)
        XCTAssertEqual(settings.boardWindowReferenceVisibleFrame, smallerArea)
        XCTAssertEqual(commitCount, 2)
    }

    func testSleepDuringResizeFitsOnWakeAndRestoresLastCommittedFrame() throws {
        let saved = DisplayRect(x: -5100, y: -4730, width: 900, height: 500)
        let smallerArea = DisplayRect(x: -5000, y: -5000, width: 1280, height: 700)
        let smaller = DisplayDescriptor(
            displayId: displayA.displayId, name: displayA.name,
            frame: smallerArea, visibleFrame: smallerArea, isPrimary: true
        )
        var settings = windowSettings(target: displayA, saved: saved)
        settings.boardWindowReferenceVisibleFrame = displayA.visibleFrame
        let box = DisplaysBox([displayA])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var commits: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, reference, _ in
            commits.append(frame)
            settings.boardWindowFrame = frame
            settings.boardWindowReferenceVisibleFrame = reference
        }
        var snapshot = boardSnapshot(cardCount: 1)
        coordinator.apply([.renderBoard(snapshot)])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertFalse(panel.occlusionState.contains(.visible))
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 50, y: 0), finish: false
        )
        XCTAssertEqual(panel.frame.width, 950)
        snapshot = boardSnapshot(cardCount: 2)
        coordinator.apply([.renderBoard(snapshot)])
        XCTAssertEqual(panel.cardViewsForTesting.count, 1, "A running resize defers card layout")

        box.displays = [smaller]
        snapshot.isDisplaySleeping = true
        coordinator.apply([.renderBoard(snapshot)])
        XCTAssertFalse(panel.isVisible, "The sleep snapshot must withdraw the panel before the sleep callback")
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isWindowInteractionActive, "The engine's sleep snapshot must cancel resize")
        XCTAssertEqual(panel.cardViewsForTesting.count, 2, "Cancellation releases deferred card layout")
        let fitted = DisplayRect(x: -5000, y: -4800, width: 900, height: 500)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "Resolve the fit after cancelling the resize")
        coordinator.setDisplaySleeping(true)

        coordinator.setDisplaySleeping(false)
        XCTAssertFalse(panel.isVisible, "The sleep callback alone cannot present a panel with a sleeping snapshot")
        XCTAssertTrue(panel.ignoresMouseEvents)
        snapshot.isDisplaySleeping = false
        coordinator.apply([.renderBoard(snapshot)])
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted)
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "A delayed mouse-up must not change the fit")
        XCTAssertTrue(commits.isEmpty, "The interrupted resize and display fit must not persist")

        box.displays = [displayA]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)
        coordinator.resetBoardWindowFrame()
        XCTAssertEqual(commits.count, 1, "Window commands work again after the interrupted resize")
    }

    func testSleepDuringMoveRestoresDragStartAndKeepsSavedOverhang() throws {
        let saved = DisplayRect(x: -5100, y: -4900, width: 900, height: 500)
        let smallerArea = DisplayRect(x: -5000, y: -5000, width: 1280, height: 510)
        let smaller = DisplayDescriptor(
            displayId: displayA.displayId, name: displayA.name,
            frame: smallerArea, visibleFrame: smallerArea, isPrimary: true
        )
        var settings = windowSettings(target: displayA, saved: saved)
        settings.boardWindowReferenceVisibleFrame = displayA.visibleFrame
        let box = DisplaysBox([displayA, displayB])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        coordinator.onBoardWindowFrameCommitted = { _, _, _ in XCTFail("An interrupted move must not save or switch displays") }
        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertFalse(panel.occlusionState.contains(.visible))
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        box.displays = [smaller, displayB]
        coordinator.relayoutIfNeeded()
        let fitted = DisplayRect(x: -5000, y: -4990, width: 900, height: 500)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted)
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 1400, y: 20), finish: false)
        XCTAssertEqual(panel.frame.minX, -3600)
        coordinator.setDisplaySleeping(true)
        XCTAssertFalse(panel.isVisible, "The sleep callback must withdraw the panel before the sleep snapshot")
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isWindowInteractionActive)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "Undo the uncommitted drag at sleep, even before a relayout")

        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 1200, y: 0))
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "Do not start a fresh drag during sleep")

        coordinator.apply([.renderBoard(boardSnapshot())])
        XCTAssertFalse(panel.isVisible, "An awake snapshot cannot present the panel during display sleep")
        XCTAssertTrue(panel.ignoresMouseEvents)

        coordinator.setDisplaySleeping(false)
        XCTAssertFalse(panel.isVisible, "Wait for placement before restoring input")
        XCTAssertTrue(panel.ignoresMouseEvents)
        box.displays = [displayA, displayB]
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.ignoresMouseEvents)
        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Restore the saved geometry, not the temporary fit")
    }

    func testHiddenRenderDuringBoardCreationDoesNotLeaveAVisiblePanel() {
        assertBoardCreationIsInterrupted { coordinator, snapshot in
            var hidden = snapshot
            hidden.isBoardHidden = true
            coordinator.apply([.renderBoard(hidden)])
        }
    }

    func testStopDuringBoardCreationDoesNotLeaveAVisiblePanel() {
        assertBoardCreationIsInterrupted { coordinator, _ in
            coordinator.stop()
        }
    }

    private func assertBoardCreationIsInterrupted(
        by interrupt: @escaping (OverlayCoordinator, BoardSnapshot) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var settings = windowSettings(target: displayA)
        settings.boardPlacement = .fullScreen
        let snapshot = boardSnapshot()
        let previousWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        weak var runningCoordinator: OverlayCoordinator?
        var didInterrupt = false
        let coordinator = OverlayCoordinator(
            displaysProvider: { [displayA] in [displayA] },
            settingsProvider: { settings },
            motionInputProvider: {
                if !didInterrupt, let runningCoordinator {
                    didInterrupt = true
                    interrupt(runningCoordinator, snapshot)
                }
                return AccessibilityMotionInput(reduceMotion: true)
            },
            snoozeOptionsProvider: { [] }
        )
        runningCoordinator = coordinator
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(snapshot)])
        let newPanels = NSApp.windows.compactMap { $0 as? DedicatedBoardPanel }
            .filter { !previousWindows.contains(ObjectIdentifier($0)) }
        defer { newPanels.filter(\.isVisible).forEach { $0.orderOut(nil) } }

        XCTAssertTrue(didInterrupt, "The rendering callback must run", file: file, line: line)
        XCTAssertNil(coordinator.boardPanelForTesting, file: file, line: line)
        XCTAssertTrue(newPanels.allSatisfy { !$0.isVisible }, file: file, line: line)
    }

    func testSelectingDifferentMonitorWithReusedIDDoesNotRestoreOldFrame() throws {
        let large = DisplayRect(x: -5000, y: -5000, width: 1280, height: 1440)
        let small = DisplayRect(x: -5000, y: -5000, width: 1280, height: 920)
        func display(_ area: DisplayRect, uuid: String) -> DisplayDescriptor {
            DisplayDescriptor(
                displayId: 1, name: displayA.name, frame: area, visibleFrame: area, isPrimary: true, uuid: uuid
            )
        }
        let original = display(large, uuid: "original")
        let resized = display(small, uuid: "original")
        let replacement = display(large, uuid: "replacement")
        let saved = DisplayRect(x: -5100, y: -4100, width: 900, height: 500)
        var settings = windowSettings(target: original, saved: saved)
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        box.displays = [resized]
        coordinator.relayoutIfNeeded()
        let fitted = DisplayRect(x: -5000, y: -4580, width: 900, height: 500)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted)

        box.displays = [replacement]
        settings.targetDisplayUUID = replacement.uuid
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), fitted, "A different monitor must not restore the old monitor's placement")
    }

    func testDisplayResizeWhileBoardIsHiddenFitsAndRestoresSavedFrame() throws {
        func display(height: Double) -> DisplayDescriptor {
            let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: height)
            return DisplayDescriptor(
                displayId: displayA.displayId, name: displayA.name, frame: frame, visibleFrame: frame, isPrimary: true
            )
        }

        let original = display(height: 1440)
        let saved = DisplayRect(x: -5100, y: -4100, width: 900, height: 500)
        var settings = windowSettings(target: original, saved: saved)
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in
            committedFrames.append(frame)
            settings.boardWindowFrame = frame
        }
        var snapshot = boardSnapshot()
        func setHidden(_ hidden: Bool) {
            settings.isBoardHidden = hidden
            snapshot.isBoardHidden = hidden
            coordinator.apply([.renderBoard(snapshot)])
        }

        coordinator.apply([.renderBoard(snapshot)])
        XCTAssertEqual(DisplayRect(nsRect: try XCTUnwrap(coordinator.boardPanelForTesting).frame), saved)
        setHidden(true)
        box.displays = [display(height: 1410)]
        coordinator.relayoutIfNeeded()
        XCTAssertNil(coordinator.boardPanelForTesting)
        setHidden(false)
        XCTAssertEqual(DisplayRect(nsRect: try XCTUnwrap(coordinator.boardPanelForTesting).frame), saved,
                       "A resize that does not cut away previously visible content must keep the deliberate left overhang")

        setHidden(true)
        snapshot.isDisplaySleeping = true
        coordinator.apply([.renderBoard(snapshot)])
        coordinator.setDisplaySleeping(true)
        box.displays = [display(height: 920)]
        coordinator.relayoutIfNeeded()
        snapshot.isDisplaySleeping = false
        coordinator.setDisplaySleeping(false)
        coordinator.apply([.renderBoard(snapshot)])
        XCTAssertNil(coordinator.boardPanelForTesting, "Waking the display must not reveal a hidden board")
        setHidden(false)

        let fitted = DisplayRect(x: -5000, y: -4580, width: 900, height: 500)
        XCTAssertEqual(DisplayRect(nsRect: try XCTUnwrap(coordinator.boardPanelForTesting).frame), fitted,
                       "A resize while hidden must not leave the header above the screen")
        setHidden(true)
        setHidden(false)
        XCTAssertEqual(DisplayRect(nsRect: try XCTUnwrap(coordinator.boardPanelForTesting).frame), fitted,
                       "Reopening while the smaller display remains must not drop the fit")

        setHidden(true)
        box.displays = [original]
        coordinator.relayoutIfNeeded()
        setHidden(false)
        XCTAssertEqual(DisplayRect(nsRect: try XCTUnwrap(coordinator.boardPanelForTesting).frame), saved,
                       "Restore the exact saved position, including deliberate overhang")
        XCTAssertTrue(committedFrames.isEmpty, "Fitting after a hidden resize must not persist the temporary frame")
        XCTAssertEqual(settings.boardWindowFrame, saved)
    }

    func testTemporaryDisplayShrinkRestoresOpenBoardToSavedFrame() throws {
        let saved = DisplayRect(x: -4900, y: -4900, width: 900, height: 600)
        var settings = windowSettings(target: displayA, saved: saved)
        let box = DisplaysBox([displayA])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in
            committedFrames.append(frame)
            settings.boardWindowFrame = frame
        }
        let snapshot = boardSnapshot()
        coordinator.apply([.renderBoard(snapshot)])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        let smallFrame = DisplayRect(x: -5000, y: -5000, width: 700, height: 400)
        box.displays = [DisplayDescriptor(
            displayId: displayA.displayId,
            name: displayA.name,
            frame: smallFrame,
            visibleFrame: smallFrame,
            isPrimary: true
        )]
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), smallFrame)
        XCTAssertTrue(committedFrames.isEmpty, "Temporary clipping must not replace the saved placement")

        box.displays = [displayA]
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Restoring the display must restore the open board's placement")
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved, "Ordinary refresh must retain the restored placement")
        XCTAssertTrue(committedFrames.isEmpty, "Display recovery must not replace the saved placement")

        coordinator.stop()
        coordinator.apply([.renderBoard(snapshot)])
        let reopened = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), saved, "Reopening the board restores the same saved placement")

        reopened.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 45, y: 30))
        let dragged = DisplayRect(x: -4855, y: -4870, width: 900, height: 600)
        XCTAssertEqual(committedFrames, [dragged])
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: reopened.frame), dragged)
        coordinator.stop()
        coordinator.apply([.renderBoard(snapshot)])
        XCTAssertEqual(coordinator.boardPanelForTesting?.frame, NSRect(displayRect: dragged))
    }

    func testRenumberedDisplayWithoutUUIDFitsAndRestoresOpenBoard() throws {
        func display(number: Int, width: Double) -> DisplayDescriptor {
            let frame = DisplayRect(x: -5000, y: -5000, width: width, height: 1080)
            return DisplayDescriptor(
                displayId: 20, name: "External (\(number))", frame: frame, visibleFrame: frame, isPrimary: false
            )
        }

        let original = display(number: 2, width: 1920)
        let saved = DisplayRect(x: -3950, y: -4900, width: 800, height: 600)
        let settings = windowSettings(target: original, saved: saved)
        let box = DisplaysBox([original])
        let coordinator = OverlayCoordinator(
            displaysProvider: { box.displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }

        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in committedFrames.append(frame) }
        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)

        box.displays = [display(number: 3, width: 1600)]
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertEqual(
            DisplayRect(nsRect: panel.frame), DisplayRect(x: -4200, y: -4900, width: 800, height: 600),
            "Renumbering must not discard the prior visible bounds needed to fit the board"
        )

        box.displays = [display(number: 3, width: 1920)]
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), saved)
        XCTAssertTrue(committedFrames.isEmpty, "The temporary fit must not replace the saved frame")
    }

    private func controlState(settings: SettingsSnapshot) -> QuickControlState {
        QuickControlState(
            settings: settings,
            connectionStatus: .connected,
            displays: [displayA],
            resolvedDisplay: displayA,
            targetDisplayName: displayA.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.12.0",
            now: Date(timeIntervalSince1970: 1_800_000_000),
            calendar: Calendar(identifier: .gregorian)
        )
    }

    func testQuickControlAndSettingsWindowExposePlacementOptions() throws {
        let windowMode = windowSettings(target: displayA)
        let panel = QuickControlPanel(callbacks: QuickControlCallbacks(), motionInputProvider: { AccessibilityMotionInput() })
        defer { panel.dismiss() }
        panel.show(
            anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24),
            state: controlState(settings: windowMode),
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 775)
        )
        XCTAssertEqual(panel.segmentedRowLabelsForTesting, ["표시 방식", "보드 배치", "항상 위", "글자 크기"])
        var quickResets = 0
        var quickCallbacks = QuickControlCallbacks()
        quickCallbacks.onResetBoardWindowFrame = { quickResets += 1 }
        panel.updateCallbacks(quickCallbacks)
        panel.update(state: controlState(settings: windowMode))
        let quickReset = try XCTUnwrap(panel.boardWindowResetButtonForTesting)
        XCTAssertEqual(quickReset.accessibilityHelp(), "보드 창 위치·크기 초기화")
        XCTAssertTrue(quickReset.accessibilityPerformPress())
        XCTAssertEqual(quickResets, 1)
        panel.update(state: controlState(settings: SettingsSnapshot(displayMode: .dedicatedBoard)))
        XCTAssertNil(panel.boardWindowResetButtonForTesting, "reset only applies to window mode")

        var placements: [BoardPlacement] = []
        var onTopToggles = 0
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectBoardPlacement = { placements.append($0) }
        callbacks.onToggleBoardWindowAlwaysOnTop = { onTopToggles += 1 }
        var settingsResets = 0
        callbacks.onResetBoardWindowFrame = { settingsResets += 1 }
        let fullScreen = SettingsSnapshot(displayMode: .dedicatedBoard)
        let controller = SettingsWindowController(state: controlState(settings: fullScreen), callbacks: callbacks)
        defer { controller.close() }

        let popup = controller.boardPlacementPopupForTesting
        let checkbox = controller.boardAlwaysOnTopCheckboxForTesting
        XCTAssertEqual(popup.itemTitles, ["전체 화면", "창 모드"])
        XCTAssertEqual(popup.indexOfSelectedItem, 0)
        XCTAssertTrue(popup.isEnabled)
        XCTAssertFalse(checkbox.isEnabled, "always-on-top only applies to window mode")
        let resetButton = controller.boardWindowResetButtonForTesting
        XCTAssertEqual(resetButton.title, "보드 창 위치·크기 초기화")
        XCTAssertFalse(resetButton.isEnabled, "reset only applies to window mode")

        popup.selectItem(at: 1)
        popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(placements, [.window])

        var onTop = windowMode
        onTop.boardWindowAlwaysOnTop = true
        controller.refresh(state: controlState(settings: onTop))
        XCTAssertEqual(popup.indexOfSelectedItem, 1)
        XCTAssertTrue(checkbox.isEnabled)
        XCTAssertEqual(checkbox.state, .on)
        checkbox.sendAction(checkbox.action, to: checkbox.target)
        XCTAssertEqual(onTopToggles, 1)
        XCTAssertTrue(resetButton.isEnabled)
        resetButton.sendAction(resetButton.action, to: resetButton.target)
        XCTAssertEqual(settingsResets, 1)

        controller.refresh(state: controlState(settings: SettingsSnapshot(displayMode: .banner, boardPlacement: .window)))
        XCTAssertTrue(popup.isEnabled, "board placement can be pre-configured in banner mode")
        XCTAssertTrue(checkbox.isEnabled, "always-on-top can be pre-configured when window placement is selected")
        XCTAssertTrue(resetButton.isEnabled, "window frame reset remains available when window placement is selected")
        checkbox.sendAction(checkbox.action, to: checkbox.target)
        XCTAssertEqual(onTopToggles, 2)
        resetButton.sendAction(resetButton.action, to: resetButton.target)
        XCTAssertEqual(settingsResets, 2)

        controller.refresh(state: controlState(settings: SettingsSnapshot(displayMode: .banner, boardPlacement: .fullScreen)))
        XCTAssertTrue(popup.isEnabled, "board placement can be pre-configured in banner mode")
        XCTAssertFalse(checkbox.isEnabled)
        XCTAssertFalse(resetButton.isEnabled)
    }

    func testWindowModeResetAndStepResizeActionsClampPersistAndOnlyExistInWindowMode() throws {
        let saved = DisplayRect(x: -4990, y: -4990, width: 1000, height: 600)
        var settings = windowSettings(target: displayA, saved: saved)
        let displays = [displayA, displayB]
        var commits: [(DisplayRect, DisplayDescriptor?)] = []
        var resetRequests = 0
        var stepRequests: [Bool] = []
        let coordinator = OverlayCoordinator(
            displaysProvider: { displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        coordinator.onBoardWindowFrameCommitted = { frame, _, movedToDisplay in commits.append((frame, movedToDisplay)) }
        coordinator.onResetBoardWindowFrame = { resetRequests += 1 }
        coordinator.onStepResizeBoardWindow = { stepRequests.append($0) }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(panel.frame, NSRect(displayRect: saved))

        // VoiceOver reaches the same actions from the window and from the header display button.
        let actionNames = ["창 크게", "창 작게", "보드 창 위치·크기 초기화"]
        let windowActions = try XCTUnwrap(panel.accessibilityCustomActions())
        XCTAssertEqual(windowActions.map(\.name), actionNames)
        XCTAssertEqual(panel.headerDisplayButtonAccessibilityActionsForTesting.map(\.name), actionNames)
        for action in windowActions {
            XCTAssertEqual(action.handler?(), true)
        }
        XCTAssertEqual(stepRequests, [true, false])
        XCTAssertEqual(resetRequests, 1)

        let menu = panel.displayMenuForTesting()
        let resetIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == "보드 창 위치·크기 초기화" })
        menu.dispatchEnabledItem(at: resetIndex)
        XCTAssertEqual(resetRequests, 2)
        XCTAssertTrue(commits.isEmpty, "requests only route outward; the overlay applies them when asked")

        // Step resize grows around the center, clamped into the target visibleFrame, and persists each step.
        coordinator.stepResizeBoardWindow(grow: true)
        let grown = BoardWindowGeometry.stepResized(saved, grow: true, in: displayA.visibleFrame)
        XCTAssertEqual(panel.frame, NSRect(displayRect: grown))
        XCTAssertEqual(commits.last?.0, grown)
        XCTAssertNil(commits.last?.1)
        for _ in 0..<6 { coordinator.stepResizeBoardWindow(grow: true) }
        XCTAssertEqual(panel.frame, NSRect(displayRect: displayA.visibleFrame))
        for _ in 0..<12 { coordinator.stepResizeBoardWindow(grow: false) }
        XCTAssertEqual(panel.frame.width, CGFloat(BoardWindowGeometry.minimumWidth))
        XCTAssertEqual(panel.frame.height, CGFloat(BoardWindowGeometry.minimumHeight))
        XCTAssertTrue(NSRect(displayRect: displayA.visibleFrame).contains(panel.frame))
        XCTAssertEqual(commits.last?.0, DisplayRect(nsRect: panel.frame))

        // Reset recenters at the default size on the target display and persists it.
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 9000, y: 9000))
        let expectedDefault = BoardWindowGeometry.defaultFrame(in: displayA.visibleFrame)
        coordinator.resetBoardWindowFrame()
        XCTAssertEqual(panel.frame, NSRect(displayRect: expectedDefault))
        XCTAssertEqual(commits.last?.0, expectedDefault)
        XCTAssertNil(commits.last?.1)
        settings.boardWindowFrame = expectedDefault
        coordinator.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, NSRect(displayRect: expectedDefault))

        // Full-screen mode exposes none of the window actions and ignores stray requests.
        settings.boardPlacement = .fullScreen
        coordinator.refreshBoardIfEligible()
        let commitCount = commits.count
        XCTAssertTrue(panel.accessibilityCustomActions()?.isEmpty ?? true)
        XCTAssertTrue(panel.headerDisplayButtonAccessibilityActionsForTesting.isEmpty)
        XCTAssertFalse(panel.displayMenuForTesting().items.contains { $0.title == "보드 창 위치·크기 초기화" })
        coordinator.resetBoardWindowFrame()
        coordinator.stepResizeBoardWindow(grow: true)
        XCTAssertEqual(panel.frame, NSRect(displayRect: displayA.frame))
        XCTAssertEqual(commits.count, commitCount)
    }

    func testSelectingAnotherDisplayMovesTheWindowCenteredAndPersists() throws {
        var settings = windowSettings(target: displayA, saved: DisplayRect(x: -4900, y: -4950, width: 1000, height: 655))
        let displays = [displayA, displayB]
        var commits: [(DisplayRect, DisplayDescriptor?)] = []
        let coordinator = OverlayCoordinator(
            displaysProvider: { displays },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        coordinator.onBoardWindowFrameCommitted = { frame, _, movedToDisplay in commits.append((frame, movedToDisplay)) }
        defer { coordinator.stop() }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(panel.frame, NSRect(x: -4900, y: -4950, width: 1000, height: 655))

        settings.targetDisplayName = displayB.name
        settings.targetDisplayId = displayB.displayId
        coordinator.relayoutIfNeeded()
        let expected = NSRect(x: -3720 + 460, y: -5000 + 200, width: 1000, height: 655)
        XCTAssertEqual(panel.frame, expected)
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits.first?.0, DisplayRect(nsRect: expected))
        XCTAssertNil(commits.first?.1)

        // Selecting the display that already holds the window leaves it where the user put it.
        settings.boardWindowFrame = DisplayRect(nsRect: expected)
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(panel.frame, expected)
        XCTAssertEqual(commits.count, 1)
    }

    func testBoardDisplayMenuIncludesPlacementAndAlwaysOnTopControls() throws {
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard, targetDisplayName: displayA.name, targetDisplayId: displayA.displayId)
        let coordinator = OverlayCoordinator(
            displaysProvider: { [self.displayA] },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        defer { coordinator.stop() }
        var selectedPlacements: [BoardPlacement] = []
        var onTopToggles = 0
        coordinator.onSelectBoardPlacement = { selectedPlacements.append($0) }
        coordinator.onToggleBoardWindowAlwaysOnTop = { onTopToggles += 1 }

        coordinator.apply([.renderBoard(boardSnapshot())])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)

        let fullMenu = panel.displayMenuForTesting()
        let fullItem = try XCTUnwrap(fullMenu.items.first(where: { $0.title == "전체 화면" }))
        let winItem = try XCTUnwrap(fullMenu.items.first(where: { $0.title == "창 모드" }))
        XCTAssertEqual(fullItem.state, .on)
        XCTAssertEqual(winItem.state, .off)
        XCTAssertFalse(fullMenu.items.contains(where: { $0.title == "창 모드에서 항상 위에 표시" }))
        XCTAssertFalse(fullMenu.items.contains(where: { $0.title == DedicatedBoardPanel.resetWindowFrameTitle }))

        let winIdx = try XCTUnwrap(fullMenu.items.firstIndex(where: { $0.title == "창 모드" }))
        fullMenu.dispatchEnabledItem(at: winIdx)
        XCTAssertEqual(selectedPlacements, [.window])

        settings.boardPlacement = .window
        settings.boardWindowAlwaysOnTop = true
        coordinator.refreshBoardIfEligible()

        let winMenu = panel.displayMenuForTesting()
        XCTAssertEqual(winMenu.items.first(where: { $0.title == "창 모드" })?.state, .on)
        XCTAssertEqual(winMenu.items.first(where: { $0.title == "전체 화면" })?.state, .off)
        let onTopItem = try XCTUnwrap(winMenu.items.first(where: { $0.title == "창 모드에서 항상 위에 표시" }))
        XCTAssertEqual(onTopItem.state, .on)
        XCTAssertTrue(winMenu.items.contains(where: { $0.title == DedicatedBoardPanel.resetWindowFrameTitle }))

        let onTopIdx = try XCTUnwrap(winMenu.items.firstIndex(where: { $0.title == "창 모드에서 항상 위에 표시" }))
        winMenu.dispatchEnabledItem(at: onTopIdx)
        XCTAssertEqual(onTopToggles, 1)
    }
}
