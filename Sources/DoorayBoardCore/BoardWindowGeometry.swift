import Foundation

/// Pure frame math for the dedicated board's window mode. All rects use global AppKit screen
/// coordinates (bottom-left origin, y grows upward), matching `DisplayDescriptor.frame`.
public enum BoardWindowGeometry {
    public static let minimumWidth: Double = 720
    public static let minimumHeight: Double = 480
    public static let defaultScreenFraction: Double = 0.6
    /// Fraction of the visibleFrame added or removed per accessible «창 크게» / «창 작게» step.
    public static let resizeStepFraction: Double = 0.1

    public struct ResizeEdges: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let left = ResizeEdges(rawValue: 1 << 0)
        public static let right = ResizeEdges(rawValue: 1 << 1)
        public static let top = ResizeEdges(rawValue: 1 << 2)
        public static let bottom = ResizeEdges(rawValue: 1 << 3)
    }

    /// Direction a resize handle's cursor points, independent of how the cursor image is produced.
    public enum ResizeCursorAxis: Equatable, Sendable {
        case horizontal
        case vertical
        /// `↖↘`: top-left and bottom-right corners.
        case diagonalTopLeftBottomRight
        /// `↗↙`: top-right and bottom-left corners.
        case diagonalTopRightBottomLeft
    }

    public static func cursorAxis(for edges: ResizeEdges) -> ResizeCursorAxis {
        let horizontal = edges.contains(.left) || edges.contains(.right)
        let vertical = edges.contains(.top) || edges.contains(.bottom)
        switch (horizontal, vertical) {
        case (true, false): return .horizontal
        case (false, _): return .vertical
        case (true, true):
            let mainDiagonal = edges.contains(.top) == edges.contains(.left)
            return mainDiagonal ? .diagonalTopLeftBottomRight : .diagonalTopRightBottomLeft
        }
    }

    public struct Placement: Equatable, Sendable {
        public let frame: DisplayRect
        /// True when the window was moved onto the target display and the new frame should be saved.
        public let shouldPersist: Bool
        /// The placement to retry after a temporary display constraint changes.
        package let unclippedFrame: DisplayRect?

        public init(frame: DisplayRect, shouldPersist: Bool) {
            self.init(frame: frame, shouldPersist: shouldPersist, unclippedFrame: nil)
        }

        fileprivate init(frame: DisplayRect, shouldPersist: Bool, unclippedFrame: DisplayRect?) {
            self.frame = frame
            self.shouldPersist = shouldPersist
            self.unclippedFrame = unclippedFrame
        }
    }

    public static func defaultFrame(in visibleFrame: DisplayRect) -> DisplayRect {
        centered(
            width: visibleFrame.width * defaultScreenFraction,
            height: visibleFrame.height * defaultScreenFraction,
            in: visibleFrame
        )
    }

    public static func centered(width: Double, height: Double, in visibleFrame: DisplayRect) -> DisplayRect {
        let w = clampedLength(width, minimum: minimumWidth, available: visibleFrame.width)
        let h = clampedLength(height, minimum: minimumHeight, available: visibleFrame.height)
        return DisplayRect(
            x: (visibleFrame.x + (visibleFrame.width - w) / 2).rounded(),
            y: (visibleFrame.y + (visibleFrame.height - h) / 2).rounded(),
            width: w,
            height: h
        )
    }

    /// Shrinks `frame` to fit `visibleFrame` (never below the minimum size unless the display is smaller)
    /// and shifts it so it lies entirely inside.
    public static func clamped(_ frame: DisplayRect, into visibleFrame: DisplayRect) -> DisplayRect {
        let w = clampedLength(frame.width, minimum: minimumWidth, available: visibleFrame.width)
        let h = clampedLength(frame.height, minimum: minimumHeight, available: visibleFrame.height)
        let x = min(max(frame.x, visibleFrame.x), visibleFrame.x + visibleFrame.width - w)
        let y = min(max(frame.y, visibleFrame.y), visibleFrame.y + visibleFrame.height - h)
        return DisplayRect(x: x, y: y, width: w, height: h)
    }

    /// The display whose full frame overlaps `frame` the most, or nil when it overlaps none.
    public static func holdingDisplay(for frame: DisplayRect, in displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        var best: (display: DisplayDescriptor, area: Double)?
        for display in displays {
            let area = intersectionArea(frame, display.frame)
            guard area > 0 else { continue }
            if best == nil || area > best!.area {
                best = (display, area)
            }
        }
        return best?.display
    }

    public static func isSameDisplay(_ lhs: DisplayDescriptor, _ rhs: DisplayDescriptor) -> Bool {
        if let lhsUUID = lhs.uuid, let rhsUUID = rhs.uuid {
            return lhsUUID == rhsUUID
        }
        return lhs.displayId == rhs.displayId && lhs.name == rhs.name
    }

    /// Resolves where the window-mode board belongs.
    /// - `current`: frame of an already visible window-mode board (nil when (re)creating the window).
    /// - `saved`: last committed frame from settings.
    /// A window that sits on a display other than `target` is moved onto `target` (restoring `saved` when it
    /// already lives there, else centered); an off-screen window is clamped into `target` without persisting,
    /// so the saved placement survives a temporary display rearrangement.
    public static func resolvePlacement(
        current: DisplayRect?,
        saved: DisplayRect?,
        target: DisplayDescriptor,
        displays: [DisplayDescriptor]
    ) -> Placement {
        guard let candidate = current ?? saved else {
            return Placement(frame: defaultFrame(in: target.visibleFrame), shouldPersist: false)
        }
        guard let holder = holdingDisplay(for: candidate, in: displays) else {
            return temporarilyClipped(candidate, into: target.visibleFrame)
        }
        if isSameDisplay(holder, target) {
            return placedOnTarget(candidate, in: target.visibleFrame)
        }
        if current != nil,
           let saved,
           let savedHolder = holdingDisplay(for: saved, in: displays),
           isSameDisplay(savedHolder, target) {
            return placedOnTarget(saved, in: target.visibleFrame)
        }
        return Placement(
            frame: centered(width: candidate.width, height: candidate.height, in: target.visibleFrame),
            shouldPersist: true
        )
    }

    private static func placedOnTarget(_ frame: DisplayRect, in visibleFrame: DisplayRect) -> Placement {
        if visibleFrame.width < minimumWidth || visibleFrame.height < minimumHeight {
            return temporarilyClipped(frame, into: visibleFrame)
        }
        return Placement(frame: withMinimumSize(frame), shouldPersist: false)
    }

    private static func temporarilyClipped(_ frame: DisplayRect, into visibleFrame: DisplayRect) -> Placement {
        let clipped = clamped(frame, into: visibleFrame)
        return Placement(frame: clipped, shouldPersist: false, unclippedFrame: clipped == frame ? nil : frame)
    }

    /// Applies a resize drag of (`dx`, `dy`) to `start` on the given edges, pinning the opposite edges.
    /// If an axis cannot fit the usual minimum, cap resizing on that axis at the display's available size.
    public static func resized(
        _ start: DisplayRect, edges: ResizeEdges, dx: Double, dy: Double, visibleFrame: DisplayRect? = nil
    ) -> DisplayRect {
        var x = start.x
        var y = start.y
        var w = start.width
        var h = start.height
        let minWidth = min(minimumWidth, start.width)
        let minHeight = min(minimumHeight, start.height)
        let maxWidth = visibleFrame.flatMap { $0.width < minimumWidth ? $0.width : nil } ?? .infinity
        let maxHeight = visibleFrame.flatMap { $0.height < minimumHeight ? $0.height : nil } ?? .infinity
        if edges.contains(.right) {
            w = min(maxWidth, max(minWidth, start.width + dx))
        } else if edges.contains(.left) {
            w = min(maxWidth, max(minWidth, start.width - dx))
            x = start.x + start.width - w
        }
        if edges.contains(.top) {
            h = min(maxHeight, max(minHeight, start.height + dy))
        } else if edges.contains(.bottom) {
            h = min(maxHeight, max(minHeight, start.height - dy))
            y = start.y + start.height - h
        }
        return DisplayRect(x: x, y: y, width: w, height: h)
    }

    /// Grows or shrinks `frame` around its center by `resizeStepFraction` of `visibleFrame`, never below the
    /// minimum size nor beyond `visibleFrame`, shifting it back inside when a grown edge would leave it.
    public static func stepResized(_ frame: DisplayRect, grow: Bool, in visibleFrame: DisplayRect) -> DisplayRect {
        let sign: Double = grow ? 1 : -1
        let w = clampedLength(
            frame.width + sign * (visibleFrame.width * resizeStepFraction).rounded(),
            minimum: minimumWidth,
            available: visibleFrame.width
        )
        let h = clampedLength(
            frame.height + sign * (visibleFrame.height * resizeStepFraction).rounded(),
            minimum: minimumHeight,
            available: visibleFrame.height
        )
        let stepped = DisplayRect(
            x: (frame.x + (frame.width - w) / 2).rounded(),
            y: (frame.y + (frame.height - h) / 2).rounded(),
            width: w,
            height: h
        )
        return clamped(stepped, into: visibleFrame)
    }

    private static func withMinimumSize(_ frame: DisplayRect) -> DisplayRect {
        guard frame.width < minimumWidth || frame.height < minimumHeight else { return frame }
        let w = max(minimumWidth, frame.width)
        let h = max(minimumHeight, frame.height)
        // Keep the top-left corner anchored, like an AppKit window growing from its title bar.
        return DisplayRect(x: frame.x, y: frame.y + frame.height - h, width: w, height: h)
    }

    private static func clampedLength(_ length: Double, minimum: Double, available: Double) -> Double {
        min(max(length, minimum), available).rounded()
    }

    private static func intersectionArea(_ a: DisplayRect, _ b: DisplayRect) -> Double {
        let w = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
        let h = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
        return (w > 0 && h > 0) ? w * h : 0
    }
}
