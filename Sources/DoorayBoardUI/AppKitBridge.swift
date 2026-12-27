import AppKit
import DoorayBoardCore
import Foundation

// MARK: - Core <-> AppKit Value Bridges

public extension NSColor {
    static func fromDoorayRGB(_ color: DoorayBoardCore.RGBColor) -> NSColor {
        NSColor(
            calibratedRed: CGFloat(color.red),
            green: CGFloat(color.green),
            blue: CGFloat(color.blue),
            alpha: CGFloat(color.alpha)
        )
    }
}

public extension NSRect {
    init(displayRect rect: DisplayRect) {
        self.init(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }
}

public extension DisplayRect {
    init(nsRect rect: NSRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
    }
}

/// WindowServer ignores `NSCursor.set()` from an app that is not frontmost unless its connection opts in
/// through the private `SetsCursorInBackground` property. The board never activates, so without this the
/// window-mode resize cursors never appear. Resolved with `dlsym` so a macOS that drops the SPI only loses
/// the cursor instead of failing to launch.
@MainActor
enum BackgroundCursorBridge {
    private typealias DefaultConnectionFn = @convention(c) () -> Int32
    private typealias SetConnectionPropertyFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    /// Replaced by tests to observe the opt-in or simulate a macOS without the SPI.
    static var enabler: @MainActor () -> Bool = enableViaSPI
    private static var outcome: Bool?

    /// Opts in on the first call and returns the cached outcome afterwards.
    @discardableResult
    static func ensureEnabled() -> Bool {
        if let outcome { return outcome }
        let result = enabler()
        outcome = result
        return result
    }

    static func reset(enabler newEnabler: @escaping @MainActor () -> Bool) {
        enabler = newEnabler
        outcome = nil
    }

    static func enableViaSPI() -> Bool {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let defaultSym = dlsym(rtldDefault, "_CGSDefaultConnection"),
              let setSym = dlsym(rtldDefault, "CGSSetConnectionProperty") else {
            return false
        }
        let defaultConnection = unsafeBitCast(defaultSym, to: DefaultConnectionFn.self)
        let setProperty = unsafeBitCast(setSym, to: SetConnectionPropertyFn.self)
        let connection = defaultConnection()
        return setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }
}

public enum ScreenBridge {
    @MainActor
    public static func descriptors(from screens: [NSScreen] = NSScreen.screens) -> [DisplayDescriptor] {
        screens.enumerated().compactMap { index, screen in
            let displayId = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return DisplayDescriptor(
                displayId: displayId,
                name: screen.localizedName,
                frame: DisplayRect(
                    x: Double(screen.frame.origin.x),
                    y: Double(screen.frame.origin.y),
                    width: Double(screen.frame.size.width),
                    height: Double(screen.frame.size.height)
                ),
                visibleFrame: DisplayRect(
                    x: Double(screen.visibleFrame.origin.x),
                    y: Double(screen.visibleFrame.origin.y),
                    width: Double(screen.visibleFrame.size.width),
                    height: Double(screen.visibleFrame.size.height)
                ),
                isPrimary: index == 0,
                uuid: CGDisplayCreateUUIDFromDisplayID(displayId)
                    .flatMap { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String? }
            )
        }
    }
}

// MARK: - Non-Focus-Stealing Overlay Panel & Accessibility Primitives

@MainActor
open class NonActivatingOverlayPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.appearance = NSAppearance(named: .darkAqua)
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.canHide = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    }

    override open var canBecomeKey: Bool { false }
    override open var canBecomeMain: Bool { false }

    public func showWithoutActivating() {
        orderFrontRegardless()
    }
}

@MainActor
open class AccessibleCardContainerView: NSView {
    public var accessibilitySummary: String = ""

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public func isAccessibilityElement() -> Bool {
        false
    }

    override public func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override public func accessibilityLabel() -> String? {
        accessibilitySummary
    }
}

@MainActor
open class AccessibleActionControlView: NSView {
    public var actionLabel: String = ""

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public func isAccessibilityElement() -> Bool {
        true
    }

    override public func accessibilityRole() -> NSAccessibility.Role? {
        .button
    }

    override public func accessibilityLabel() -> String? {
        actionLabel
    }
}

// MARK: - Frozen Overlay Coordinator Contract (Stage 3 Worker 3)

@MainActor
public protocol OverlayCoordinatorProtocol: AnyObject {
    func apply(_ effects: [BoardEffect])
    func setScreenLocked(_ locked: Bool)
    func setDisplaySleeping(_ sleeping: Bool)
    func stop()
}

// MARK: - Swift 6 Nonisolated-Deinit Cleanup Boxes

final class MainActorTimerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    func set(_ newTimer: Timer?) {
        lock.lock()
        let old = timer
        timer = newTimer
        lock.unlock()
        if let old {
            if Thread.isMainThread {
                old.invalidate()
            } else {
                nonisolated(unsafe) let timerToInvalidate = old
                DispatchQueue.main.async {
                    timerToInvalidate.invalidate()
                }
            }
        }
    }

    func invalidate() {
        set(nil)
    }

    @MainActor
    func fireForTesting() {
        lock.lock()
        let scheduled = timer
        lock.unlock()
        scheduled?.fire()
    }
}

final class WorkItemBox: @unchecked Sendable {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?

    var isPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return workItem != nil
    }

    func replace(with newItem: DispatchWorkItem?) {
        lock.lock()
        let old = workItem
        workItem = newItem
        lock.unlock()
        old?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }
}

// MARK: - macOS 26+ Liquid Glass Surface Factory (with macOS 14-15 & Reduce Transparency Fallback)

@MainActor
public enum GlassSurfaceFactory {
    public static func makeContainer(
        frame: NSRect,
        spacing: CGFloat = 0,
        reduceTransparency: Bool
    ) -> (container: NSView, contentHost: NSView) {
        #if canImport(FoundationModels)
        if !reduceTransparency, #available(macOS 26.0, *) {
            let group = NSGlassEffectContainerView(frame: frame)
            group.autoresizingMask = [.width, .height]
            group.spacing = spacing
            let contentHost = NSView(frame: NSRect(origin: .zero, size: frame.size))
            contentHost.autoresizingMask = [.width, .height]
            group.contentView = contentHost
            return (group, contentHost)
        }
        #endif
        let view = NSView(frame: frame)
        view.autoresizingMask = [.width, .height]
        return (view, view)
    }

    public static func makeSurface(
        frame: NSRect,
        cornerRadius: CGFloat,
        tintColor: NSColor? = nil,
        reduceTransparency: Bool,
        fallbackMaterial: NSVisualEffectView.Material = .hudWindow
    ) -> (container: NSView, contentHost: NSView) {
        #if canImport(FoundationModels)
        if !reduceTransparency, #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.autoresizingMask = [.width, .height]
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            glass.tintColor = tintColor
            let contentHost = NSView(frame: NSRect(origin: .zero, size: frame.size))
            contentHost.autoresizingMask = [.width, .height]
            glass.contentView = contentHost
            return (glass, contentHost)
        }
        #endif

        let effectView = NSVisualEffectView(frame: frame)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = fallbackMaterial
        effectView.blendingMode = .behindWindow
        effectView.state = reduceTransparency ? .inactive : .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = cornerRadius
        effectView.layer?.cornerCurve = .continuous
        effectView.layer?.masksToBounds = true
        if reduceTransparency {
            effectView.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor
        }
        return (effectView, effectView)
    }
}

// MARK: - Bitmap Text

/// Single-line text that supplies its own bitmap as the layer contents.
///
/// When large text changes on a Retina display, Core Animation can redraw the layer's backing store on the GPU and hold
/// tens of megabytes for about a second. A bitmap drawn here never takes that path. `NSTextField` cannot do this: a
/// private subview draws its text.
@MainActor
final class BitmapTextView: NSView {
    private let cell = NSTextFieldCell(textCell: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var stringValue: String {
        get { cell.stringValue }
        set {
            guard cell.stringValue != newValue else { return }
            cell.stringValue = newValue
            setAccessibilityValue(newValue)
            textDidChange()
        }
    }

    var font: NSFont? {
        get { cell.font }
        set {
            guard cell.font != newValue else { return }
            cell.font = newValue
            textDidChange()
        }
    }

    var textColor: NSColor? {
        get { cell.textColor }
        set {
            guard cell.textColor != newValue else { return }
            cell.textColor = newValue
            needsDisplay = true
        }
    }

    private func textDidChange() {
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let size = cell.cellSize
        return NSSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    // The backing scale or the color space of the display changed.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer else { return }
        let scale = window?.backingScaleFactor ?? 1
        // Matching the window's color space spares Core Animation a converted copy.
        let windowSpace = window?.colorSpace?.cgColorSpace
        let space = windowSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space, let context = CGContext(
            data: nil, width: Int((bounds.width * scale).rounded(.up)), height: Int((bounds.height * scale).rounded(.up)),
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            layer.contents = nil
            return
        }
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        cell.draw(withFrame: bounds, in: self)
        NSGraphicsContext.restoreGraphicsState()
        layer.contentsScale = scale
        layer.contents = context.makeImage()
    }
}

// MARK: - Layout Audit (testing hooks)

@MainActor
enum LayoutAudit {
    /// Visible text fields, buttons and images under `root` that spill outside `container` or are squeezed below one text line.
    static func clippedViews(in root: NSView, container: NSView) -> [String] {
        var issues: [String] = []
        visit(root, container: container, issues: &issues)
        return issues
    }

    private static func visit(_ view: NSView, container: NSView, issues: inout [String]) {
        guard !view.isHidden else { return }
        let name = describe(view)
        if view is NSTextField || view is BitmapTextView || view is PillActionButton || view is NSImageView {
            let rect = view.convert(view.bounds, to: container)
            if rect.minX < -0.5 || rect.minY < -0.5 || rect.maxX > container.bounds.width + 0.5 || rect.maxY > container.bounds.height + 0.5 {
                issues.append("outside: \(name)")
            }
            if let label = view as? NSTextField, !label.stringValue.isEmpty,
               let font = (label.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont) ?? label.font {
                let oneLine = ceil(font.ascender - font.descender)
                if view.frame.height + 1 < oneLine {
                    issues.append("squeezed: \(name)")
                }
                if label.maximumNumberOfLines == 1, view.frame.height + 0.5 < label.intrinsicContentSize.height {
                    issues.append("compressed: \(name)")
                }
                let truncates = [.byTruncatingTail, .byTruncatingMiddle, .byTruncatingHead].contains(label.lineBreakMode)
                if !truncates, label.cell?.wraps != true, view.frame.width + 1 < label.intrinsicContentSize.width {
                    issues.append("cut off: \(name)")
                }
            }
            if view is BitmapTextView,
               view.frame.width + 1 < view.intrinsicContentSize.width || view.frame.height + 0.5 < view.intrinsicContentSize.height {
                issues.append("cut off: \(name)")
            }
            if view.frame.width < 0.5 {
                issues.append("collapsed: \(name)")
            }
        }
        for sub in view.subviews {
            visit(sub, container: container, issues: &issues)
        }
    }

    private static func describe(_ view: NSView) -> String {
        if let label = view as? NSTextField { return label.stringValue }
        if let text = view as? BitmapTextView { return text.stringValue }
        if let button = view as? PillActionButton { return "button \(button.toolTip ?? "")" }
        return String(describing: type(of: view))
    }
}
