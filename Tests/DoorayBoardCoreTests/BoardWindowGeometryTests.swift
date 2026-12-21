import DoorayBoardCore
import Foundation
import Testing

@Suite("Board window-mode geometry")
struct BoardWindowGeometryTests {
    private let left = DisplayDescriptor(
        displayId: 1,
        name: "Left",
        frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
        isPrimary: true
    )
    private let right = DisplayDescriptor(
        displayId: 2,
        name: "Right",
        frame: DisplayRect(x: 1440, y: -200, width: 2560, height: 1440),
        visibleFrame: DisplayRect(x: 1440, y: -200, width: 2560, height: 1415),
        isPrimary: false
    )

    @Test("First placement is ~60% of the target visibleFrame, centered, and not persisted")
    func defaultPlacement() {
        let placement = BoardWindowGeometry.resolvePlacement(current: nil, saved: nil, target: right, displays: [left, right])
        #expect(placement.shouldPersist == false)
        #expect(placement.frame == DisplayRect(x: 1952, y: 83, width: 1536, height: 849))
    }

    @Test("Default placement never goes below the minimum size but still fits a small display")
    func defaultPlacementRespectsMinimumAndDisplaySize() {
        let small = DisplayRect(x: 0, y: 0, width: 1000, height: 600)
        let frame = BoardWindowGeometry.defaultFrame(in: small)
        #expect(frame.width == BoardWindowGeometry.minimumWidth)
        #expect(frame.height == BoardWindowGeometry.minimumHeight)
        let tiny = DisplayRect(x: 0, y: 0, width: 600, height: 400)
        #expect(BoardWindowGeometry.defaultFrame(in: tiny) == tiny)
    }

    @Test("A saved frame on the target display is restored as-is")
    func savedFrameRestored() {
        let saved = DisplayRect(x: 100, y: 120, width: 900, height: 600)
        let placement = BoardWindowGeometry.resolvePlacement(current: nil, saved: saved, target: left, displays: [left, right])
        #expect(placement == BoardWindowGeometry.Placement(frame: saved, shouldPersist: false))
    }

    @Test("A saved frame that intersects no connected screen is clamped into the target visibleFrame without persisting")
    func offscreenSavedFrameClamped() {
        let unplugged = DisplayRect(x: 5000, y: 3000, width: 3000, height: 1000)
        let placement = BoardWindowGeometry.resolvePlacement(current: nil, saved: unplugged, target: left, displays: [left, right])
        #expect(placement.shouldPersist == false)
        #expect(placement.frame == DisplayRect(x: 0, y: 0, width: 1440, height: 875))

        let current = DisplayRect(x: -3000, y: 100, width: 800, height: 500)
        let clamped = BoardWindowGeometry.resolvePlacement(current: current, saved: nil, target: left, displays: [left, right])
        #expect(clamped.frame == DisplayRect(x: 0, y: 100, width: 800, height: 500))
    }

    @Test("A window on another display moves to the target: saved frame when it lives there, else centered and persisted")
    func windowFollowsTargetDisplay() {
        let onRight = DisplayRect(x: 2000, y: 0, width: 1000, height: 700)
        let centered = BoardWindowGeometry.resolvePlacement(current: onRight, saved: onRight, target: left, displays: [left, right])
        #expect(centered == BoardWindowGeometry.Placement(
            frame: DisplayRect(x: 220, y: 88, width: 1000, height: 700),
            shouldPersist: true
        ))

        let savedOnLeft = DisplayRect(x: 40, y: 50, width: 800, height: 600)
        let restored = BoardWindowGeometry.resolvePlacement(current: onRight, saved: savedOnLeft, target: left, displays: [left, right])
        #expect(restored == BoardWindowGeometry.Placement(frame: savedOnLeft, shouldPersist: false))

        let huge = DisplayRect(x: 1500, y: -100, width: 2400, height: 1300)
        let shrunk = BoardWindowGeometry.resolvePlacement(current: huge, saved: nil, target: left, displays: [left, right])
        #expect(shrunk.frame == DisplayRect(x: 0, y: 0, width: 1440, height: 875))
    }

    @Test(arguments: [-100.0, 100.0])
    func v77RestoresSameSavedFrameAfterDisplayReturns(x: Double) {
        let saved = DisplayRect(x: x, y: 100, width: 800, height: 600)
        let displays = [left, right]
        let withoutLeft = BoardWindowGeometry.resolvePlacement(current: nil, saved: saved, target: right, displays: [right])
        #expect(withoutLeft.frame == DisplayRect(x: 1440, y: 100, width: 800, height: 600))
        #expect(!withoutLeft.shouldPersist)
        let cold = BoardWindowGeometry.resolvePlacement(current: nil, saved: saved, target: left, displays: displays)
        let warm = BoardWindowGeometry.resolvePlacement(current: withoutLeft.frame, saved: saved, target: left, displays: displays)
        #expect(cold.frame == saved)
        #expect(!cold.shouldPersist && !warm.shouldPersist)
        #expect(warm.frame == saved)
    }

    @Test("Holding display is the one with the largest overlap")
    func holdingDisplayUsesLargestOverlap() {
        let straddling = DisplayRect(x: 1200, y: 100, width: 1000, height: 600)
        #expect(BoardWindowGeometry.holdingDisplay(for: straddling, in: [left, right])?.displayId == 2)
        let mostlyLeft = DisplayRect(x: 800, y: 100, width: 1000, height: 600)
        #expect(BoardWindowGeometry.holdingDisplay(for: mostlyLeft, in: [left, right])?.displayId == 1)
        #expect(BoardWindowGeometry.holdingDisplay(for: DisplayRect(x: -900, y: 0, width: 800, height: 600), in: [left, right]) == nil)
    }

    @Test("Edge resize pins the opposite edge and stops at the minimum size")
    func resizeMath() {
        let start = DisplayRect(x: 100, y: 100, width: 1000, height: 700)
        #expect(BoardWindowGeometry.resized(start, edges: [.right, .top], dx: 50, dy: 40)
            == DisplayRect(x: 100, y: 100, width: 1050, height: 740))
        #expect(BoardWindowGeometry.resized(start, edges: [.left, .bottom], dx: 100, dy: 50)
            == DisplayRect(x: 200, y: 150, width: 900, height: 650))
        let floor = BoardWindowGeometry.resized(start, edges: [.left, .bottom], dx: 900, dy: 900)
        #expect(floor == DisplayRect(
            x: 1100 - BoardWindowGeometry.minimumWidth,
            y: 800 - BoardWindowGeometry.minimumHeight,
            width: BoardWindowGeometry.minimumWidth,
            height: BoardWindowGeometry.minimumHeight
        ))
        #expect(BoardWindowGeometry.resized(start, edges: [.right], dx: 0, dy: 300) == start)
    }

    @Test("Each resize handle maps to its own cursor axis: sides are straight, corners diagonal")
    func resizeCursorAxisMapping() {
        #expect(BoardWindowGeometry.cursorAxis(for: .left) == .horizontal)
        #expect(BoardWindowGeometry.cursorAxis(for: .right) == .horizontal)
        #expect(BoardWindowGeometry.cursorAxis(for: .top) == .vertical)
        #expect(BoardWindowGeometry.cursorAxis(for: .bottom) == .vertical)
        #expect(BoardWindowGeometry.cursorAxis(for: [.top, .left]) == .diagonalTopLeftBottomRight)
        #expect(BoardWindowGeometry.cursorAxis(for: [.bottom, .right]) == .diagonalTopLeftBottomRight)
        #expect(BoardWindowGeometry.cursorAxis(for: [.top, .right]) == .diagonalTopRightBottomLeft)
        #expect(BoardWindowGeometry.cursorAxis(for: [.bottom, .left]) == .diagonalTopRightBottomLeft)
    }

    @Test("Step resize grows/shrinks around the center by a tenth of the visibleFrame")
    func stepResizeAroundCenter() {
        let visible = left.visibleFrame
        let frame = DisplayRect(x: 300, y: 200, width: 900, height: 600)
        #expect(BoardWindowGeometry.stepResized(frame, grow: true, in: visible)
            == DisplayRect(x: 228, y: 156, width: 1044, height: 688))
        #expect(BoardWindowGeometry.stepResized(frame, grow: false, in: visible)
            == DisplayRect(x: 372, y: 244, width: 756, height: 512))
    }

    @Test("Step resize stops at the minimum size and never leaves the visibleFrame")
    func stepResizeClamps() {
        let visible = left.visibleFrame
        let nearMinimum = DisplayRect(x: 300, y: 200, width: 760, height: 500)
        #expect(BoardWindowGeometry.stepResized(nearMinimum, grow: false, in: visible)
            == DisplayRect(x: 320, y: 210, width: 720, height: 480))
        let nearFull = DisplayRect(x: 0, y: 0, width: 1400, height: 850)
        #expect(BoardWindowGeometry.stepResized(nearFull, grow: true, in: visible) == visible)
        let atRightEdge = DisplayRect(x: 700, y: 100, width: 740, height: 500)
        #expect(BoardWindowGeometry.stepResized(atRightEdge, grow: true, in: visible)
            == DisplayRect(x: 556, y: 56, width: 884, height: 588))
    }
}
