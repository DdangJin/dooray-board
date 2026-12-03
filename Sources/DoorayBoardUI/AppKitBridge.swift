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
                isPrimary: index == 0
            )
        }
    }
}

// MARK: - Non-Focus-Stealing Overlay Panel & Accessibility Skeletons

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

// MARK: - Offscreen Header Layout Probe (Verifies Non-Overlapping Stacks at Narrow/Portrait Widths)

@MainActor
public final class HeaderLayoutProbeView: NSView {
    public let headerLeftStack = NSStackView()
    public let headerRightStack = NSStackView()

    public var headerLeftFrame: NSRect { headerLeftStack.frame }
    public var headerRightFrame: NSRect { headerRightStack.frame }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayout() {
        headerLeftStack.translatesAutoresizingMaskIntoConstraints = false
        headerLeftStack.orientation = .horizontal
        headerLeftStack.spacing = 8
        headerLeftStack.detachesHiddenViews = true
        headerLeftStack.setContentHuggingPriority(.required, for: .horizontal)

        headerRightStack.translatesAutoresizingMaskIntoConstraints = false
        headerRightStack.orientation = .horizontal
        headerRightStack.spacing = 6
        headerRightStack.detachesHiddenViews = true
        headerRightStack.setContentHuggingPriority(.required, for: .horizontal)

        let leftTitle = NSTextField(labelWithString: "DoorayBoard")
        let roomBadge = NSTextField(labelWithString: "대화방 2개")
        let highBadge = NSTextField(labelWithString: "중요 1건")
        headerLeftStack.addArrangedSubview(leftTitle)
        headerLeftStack.addArrangedSubview(roomBadge)
        headerLeftStack.addArrangedSubview(highBadge)

        let pausePill = NSTextField(labelWithString: "일시정지")
        let settingsPill = NSTextField(labelWithString: "설정")
        headerRightStack.addArrangedSubview(pausePill)
        headerRightStack.addArrangedSubview(settingsPill)

        addSubview(headerLeftStack)
        addSubview(headerRightStack)

        NSLayoutConstraint.activate([
            headerLeftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            headerLeftStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            headerRightStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            headerRightStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            headerLeftStack.trailingAnchor.constraint(lessThanOrEqualTo: headerRightStack.leadingAnchor, constant: -8),
        ])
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
