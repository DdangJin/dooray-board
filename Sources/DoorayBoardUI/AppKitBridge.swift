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

    static func selectionName(for display: DisplayDescriptor, among displays: [DisplayDescriptor]) -> String {
        let sameName = displays.lazy.filter { $0.displayId != display.displayId && $0.name == display.name }
        guard !sameName.isEmpty else { return display.name }
        let x = Int(display.frame.x)
        let y = Int(display.frame.y)
        if sameName.contains(where: { Int($0.frame.x) == x && Int($0.frame.y) == y }) {
            return "\(display.name) [화면 ID \(display.displayId)]"
        }
        return "\(display.name) [위치 \(x), \(y)]"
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
        ignoresMouseEvents = true
        animationBehavior = .none
        self.hidesOnDeactivate = false
        self.canHide = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    }

    override open var canBecomeKey: Bool { false }
    override open var canBecomeMain: Bool { false }

    private(set) var isRetired = false
    var allowsOverlayInput: Bool { true }

    func suspendInput() {
        ignoresMouseEvents = true
    }

    func retireInput() {
        isRetired = true
        suspendInput()
    }

    func resumeInputIfPresented() {
        ignoresMouseEvents = isRetired || !isVisible || alphaValue <= 0 || frame.isEmpty
            || contentView?.bounds.isEmpty != false || !allowsOverlayInput
    }

    public func showWithoutActivating() {
        guard !isRetired else { return }
        orderFrontRegardless()
        resumeInputIfPresented()
    }

    override open func orderOut(_ sender: Any?) {
        suspendInput()
        super.orderOut(sender)
    }

    override open func close() {
        retireInput()
        super.close()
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

/// A label that draws into its own bitmap.
///
/// When large or long text changes on a Retina display, Core Animation can redraw the layer's backing store on the GPU and
/// hold tens of megabytes for about a second. Supplying the bitmap avoids the backing store, so it never takes that path.
@MainActor
final class BitmapTextField: NSTextField {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // AppKit never redraws a custom backing layer by default.
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let layer = BitmapTextLayer()
        layer.minimumHeight = { [weak self] in self?.firstLineHeight ?? 0 }
        return layer
    }

    // Overriding this makes the field draw its own text. Otherwise a private subview draws it in a layer of its own.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
    }

    private var firstLineHeight: CGFloat {
        let text = attributedStringValue
        let font = text.length > 0 ? text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? font : font
        return font.map { ceil($0.ascender - $0.descender) } ?? 0
    }

    // AppKit leaves the scale of a custom backing layer to the view.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window, let layer = layer as? BitmapTextLayer else { return }
        layer.contentsScale = window.backingScaleFactor
        layer.colorSpace = window.colorSpace?.cgColorSpace
        needsDisplay = true
    }
}

private final class BitmapTextLayer: CALayer {
    /// Matching the window's color space spares Core Animation a converted copy.
    var colorSpace: CGColorSpace?
    /// A field squeezed below one line still shows that line whole, like any label.
    var minimumHeight: @MainActor () -> CGFloat = { 0 }

    override func display() {
        let minimumHeight = minimumHeight
        let height = bounds.isEmpty ? 0 : max(bounds.height, MainActor.assumeIsolated { minimumHeight() })
        // Unscaled contents pinned to the top can extend below the bounds.
        contentsGravity = contentsAreFlipped() ? .bottomLeft : .topLeft
        let space = colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space, let context = CGContext(
            data: nil, width: Int((bounds.width * contentsScale).rounded(.up)), height: Int((height * contentsScale).rounded(.up)),
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            contents = nil
            return
        }
        if contentsAreFlipped() {
            context.translateBy(x: 0, y: CGFloat(context.height))
            context.scaleBy(x: contentsScale, y: -contentsScale)
        } else {
            context.scaleBy(x: contentsScale, y: contentsScale)
        }
        draw(in: context)
        contents = context.makeImage()
    }
}

// MARK: - Layout Audit (testing hooks)

@MainActor
extension NSView {
    /// The frame that shows the whole content. `intrinsicContentSize` describes the alignment rectangle,
    /// which for a text field leaves out the padding that its frame needs on both sides.
    var fittedFrameSize: NSSize {
        frame(forAlignmentRect: NSRect(origin: .zero, size: intrinsicContentSize)).size
    }
}

@MainActor
enum LayoutAudit {
    /// Visible text fields, buttons and images under `root` that spill outside `container` or are squeezed below one text line,
    /// and plain containers that ask to hug their content but are wider or taller than it.
    static func clippedViews(in root: NSView, container: NSView) -> [String] {
        var issues: [String] = []
        visit(root, container: container, issues: &issues)
        return issues
    }

    private static func visit(_ view: NSView, container: NSView, issues: inout [String]) {
        guard !view.isHidden else { return }
        let name = describe(view)
        if view is NSTextField || view is PillActionButton || view is NSImageView {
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
                if !truncates, label.cell?.wraps != true, view.frame.width + 0.5 < label.fittedFrameSize.width {
                    issues.append("cut off: \(name)")
                }
            }
            if view.frame.width < 0.5 {
                issues.append("collapsed: \(name)")
            }
        }
        if type(of: view) == NSView.self, view.contentHuggingPriority(for: .horizontal) == .required,
           !view.subviews.isEmpty {
            let fitting = view.fittingSize
            if view.frame.width > fitting.width + 1 || view.frame.height > fitting.height + 1 {
                issues.append("stretched: \(describe(view))")
            }
        }
        for sub in view.subviews {
            visit(sub, container: container, issues: &issues)
        }
    }

    private static func describe(_ view: NSView) -> String {
        if let label = view as? NSTextField { return label.stringValue }
        if let button = view as? PillActionButton { return "button \(button.toolTip ?? "")" }
        return String(describing: type(of: view))
    }
}
