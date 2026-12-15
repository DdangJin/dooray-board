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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways],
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

    override func mouseExited(with event: NSEvent) {
        // Keep the resize cursor while a drag that started here is still in flight.
        if NSEvent.pressedMouseButtons == 0 {
            NSCursor.arrow.set()
        }
    }

    var resizeCursor: NSCursor {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: Self.cursorPosition(for: edges), directions: .all)
        }
        if edges.contains(.left) || edges.contains(.right) {
            return edges.contains(.top) || edges.contains(.bottom) ? .crosshair : .resizeLeftRight
        }
        return .resizeUpDown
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
