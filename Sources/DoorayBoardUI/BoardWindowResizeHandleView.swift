import AppKit
import DoorayBoardCore
import Foundation

/// Invisible edge/corner strip of the window-mode board. A borderless, never-key panel gets no system
/// edge resizing, so `DedicatedBoardPanel.sendEvent(_:)` drives the resize gesture when a mouse-down
/// lands on one of these; the view itself only claims the hit area and shows the resize cursor.
@MainActor
final class BoardWindowResizeHandleView: NSView {
    static let edgeThickness: CGFloat = 6
    static let cornerLength: CGFloat = 16

    let edges: BoardWindowGeometry.ResizeEdges
    private var trackingArea: NSTrackingArea?

    init(edges: BoardWindowGeometry.ResizeEdges) {
        self.edges = edges
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// Lays out the eight handles along `bounds` of their (non-flipped) superview.
    static func makeAll() -> [BoardWindowResizeHandleView] {
        let all: [BoardWindowGeometry.ResizeEdges] = [
            .left, .right, .top, .bottom,
            [.top, .left], [.top, .right], [.bottom, .left], [.bottom, .right],
        ]
        return all.map { BoardWindowResizeHandleView(edges: $0) }
    }

    func layout(in bounds: NSRect) {
        let t = Self.edgeThickness
        let c = Self.cornerLength
        let rect: NSRect
        switch edges {
        case .left: rect = NSRect(x: 0, y: c, width: t, height: max(0, bounds.height - 2 * c))
        case .right: rect = NSRect(x: bounds.width - t, y: c, width: t, height: max(0, bounds.height - 2 * c))
        case .top: rect = NSRect(x: c, y: bounds.height - t, width: max(0, bounds.width - 2 * c), height: t)
        case .bottom: rect = NSRect(x: c, y: 0, width: max(0, bounds.width - 2 * c), height: t)
        case [.top, .left]: rect = NSRect(x: 0, y: bounds.height - c, width: c, height: c)
        case [.top, .right]: rect = NSRect(x: bounds.width - c, y: bounds.height - c, width: c, height: c)
        case [.bottom, .left]: rect = NSRect(x: 0, y: 0, width: c, height: c)
        default: rect = NSRect(x: bounds.width - c, y: 0, width: c, height: c)
        }
        frame = rect
        autoresizingMask = Self.autoresizingMask(for: edges)
    }

    private static func autoresizingMask(for edges: BoardWindowGeometry.ResizeEdges) -> NSView.AutoresizingMask {
        var mask: NSView.AutoresizingMask = []
        if edges.contains(.left) { mask.insert(.maxXMargin) }
        if edges.contains(.right) { mask.insert(.minXMargin) }
        if edges.contains(.top) { mask.insert(.minYMargin) }
        if edges.contains(.bottom) { mask.insert(.maxYMargin) }
        if !edges.contains(.left) && !edges.contains(.right) { mask.insert(.width) }
        if !edges.contains(.top) && !edges.contains(.bottom) { mask.insert(.height) }
        return mask
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }

    override func mouseDown(with event: NSEvent) {}

    // The board panel never activates DoorayBoard, and AppKit only delivers `cursorUpdate(with:)` (and honors
    // cursor rects) for the active app. `.activeAlways` enter/move/exit events do arrive while inactive, so the
    // cursor is set from them and re-asserted on every move, since other apps' cursor changes can override it.
    // Those background `set()` calls only reach the screen once `BackgroundCursorBridge` has opted in, which
    // `DedicatedBoardPanel` does when it installs the handles.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        resizeCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        resizeCursor.set()
    }

    override func mouseMoved(with event: NSEvent) {
        resizeCursor.set()
    }

    override func mouseExited(with event: NSEvent) {
        // A resize drag that started here keeps its cursor; `DedicatedBoardPanel` restores it on mouse-up.
        if NSEvent.pressedMouseButtons == 0 {
            NSCursor.arrow.set()
        }
    }

    var resizeCursor: NSCursor { Self.cursor(for: edges) }

    static func cursor(for edges: BoardWindowGeometry.ResizeEdges) -> NSCursor {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: cursorPosition(for: edges), directions: .all)
        }
        switch BoardWindowGeometry.cursorAxis(for: edges) {
        case .horizontal: return .resizeLeftRight
        case .vertical: return .resizeUpDown
        case .diagonalTopLeftBottomRight: return diagonalTopLeftBottomRightCursor
        case .diagonalTopRightBottomLeft: return diagonalTopRightBottomLeftCursor
        }
    }

    // macOS 14 has no public diagonal resize cursor; these are drawn once from SF Symbols whose arrows point
    // outward (`arrow.up.right.and.arrow.down.left` points inward, so it is not used).
    private static let diagonalTopLeftBottomRightCursor = symbolCursor("arrow.up.left.and.arrow.down.right")
    private static let diagonalTopRightBottomLeftCursor = symbolCursor("arrow.down.left.and.arrow.up.right")

    /// Black symbol on a white halo, like the system resize cursors, so it reads on light and dark content.
    private static func symbolCursor(_ symbolName: String) -> NSCursor {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else {
            return .crosshair
        }
        let halo: CGFloat = 1.5
        let size = NSSize(width: ceil(symbol.size.width + halo * 2), height: ceil(symbol.size.height + halo * 2))
        let white = tinted(symbol, .white)
        let black = tinted(symbol, .black)
        let image = NSImage(size: size, flipped: false) { bounds in
            let origin = NSPoint(
                x: (bounds.width - symbol.size.width) / 2,
                y: (bounds.height - symbol.size.height) / 2
            )
            for dx in [-halo, 0, halo] {
                for dy in [-halo, 0, halo] where dx != 0 || dy != 0 {
                    white.draw(at: NSPoint(x: origin.x + dx, y: origin.y + dy), from: .zero, operation: .sourceOver, fraction: 1)
                }
            }
            black.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }

    private static func tinted(_ symbol: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: symbol.size, flipped: false) { bounds in
            symbol.draw(in: bounds)
            color.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
    }

    @available(macOS 15.0, *)
    private static func cursorPosition(for edges: BoardWindowGeometry.ResizeEdges) -> NSCursor.FrameResizePosition {
        switch edges {
        case .left: return .left
        case .right: return .right
        case .top: return .top
        case .bottom: return .bottom
        case [.top, .left]: return .topLeft
        case [.top, .right]: return .topRight
        case [.bottom, .left]: return .bottomLeft
        default: return .bottomRight
        }
    }
}
