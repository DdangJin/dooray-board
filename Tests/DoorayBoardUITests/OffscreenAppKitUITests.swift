import AppKit
import DoorayBoardCore
import DoorayBoardUI
import XCTest

extension NSMenu {
    /// Dispatch an already-built, enabled item through AppKit without flashing
    /// the menu. Use native selection when testing disabled items or tracking.
    @MainActor
    func dispatchEnabledItem(at index: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard let item = item(at: index), item.isEnabled, let action = item.action else {
            XCTFail("Expected an enabled menu action at index \(index)", file: file, line: line)
            return
        }
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item),
                      item.title, file: file, line: line)
    }
}

@MainActor
private final class HeaderLayoutProbeView: NSView {
    let headerLeftStack = NSStackView()
    let headerRightStack = NSStackView()

    var headerLeftFrame: NSRect { headerLeftStack.frame }
    var headerRightFrame: NSRect { headerRightStack.frame }

    override init(frame frameRect: NSRect) {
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

@MainActor
final class OffscreenAppKitUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testNonActivatingOverlayPanelNeverStealsFocus() {
        let panel = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 220))
        defer { panel.close() }

        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)

        panel.showWithoutActivating()
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(panel.isMainWindow)
    }

    func testNonActivatingOverlayAcceptsInputOnlyWhilePresented() {
        let panel = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 220))
        defer { panel.orderOut(nil) }

        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents, "An unordered panel must start with input disabled")

        panel.showWithoutActivating()
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(panel.isMainWindow)

        panel.orderOut(nil)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents, "Ordering out must withdraw input")

        panel.showWithoutActivating()
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.ignoresMouseEvents, "Ordering out is reversible")
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(panel.isMainWindow)

        panel.close()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents)

        panel.showWithoutActivating()
        XCTAssertFalse(panel.isVisible, "A stale show request must not reopen a closed panel")
        XCTAssertTrue(panel.ignoresMouseEvents)
    }

    func testAccessibleCardContainerAndChildControl() {
        let container = AccessibleCardContainerView(frame: NSRect(x: 0, y: 0, width: 320, height: 140))
        container.accessibilitySummary = "프로덕션 배포방 알림 1건"

        let button = AccessibleActionControlView(frame: NSRect(x: 12, y: 12, width: 80, height: 28))
        button.actionLabel = "닫기"
        container.addSubview(button)

        XCTAssertTrue(container.acceptsFirstMouse(for: nil))
        XCTAssertFalse(container.isAccessibilityElement())
        XCTAssertEqual(container.accessibilityRole(), .group)
        XCTAssertEqual(container.accessibilityLabel(), "프로덕션 배포방 알림 1건")

        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        XCTAssertTrue(button.isAccessibilityElement())
        XCTAssertEqual(button.accessibilityRole(), .button)
        XCTAssertEqual(button.accessibilityLabel(), "닫기")
    }

    func testNarrowAndPortraitHeaderDoesNotOverlap() {
        for size in [NSSize(width: 960, height: 540), NSSize(width: 720, height: 1280)] {
            let panel = NonActivatingOverlayPanel(contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size))
            let header = HeaderLayoutProbeView(frame: NSRect(origin: .zero, size: NSSize(width: size.width, height: 56)))
            panel.contentView = header
            header.layoutSubtreeIfNeeded()

            let left = header.headerLeftFrame
            let right = header.headerRightFrame
            XCTAssertGreaterThan(left.width, 0)
            XCTAssertGreaterThan(right.width, 0)
            XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.5, "Header overlapped at \(Int(size.width))x\(Int(size.height))")
            panel.close()
        }
    }

    func testLightModeColorLuminanceBridge() throws {
        let aqua = try XCTUnwrap(NSAppearance(named: .aqua))
        aqua.performAsCurrentDrawingAppearance {
            let color = NSColor.fromDoorayRGB(DoorayColorParser.parse("#ff9f0a"))
            let srgb = color.usingColorSpace(.sRGB)
            XCTAssertNotNil(srgb)
            if let srgb {
                let lum = 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent
                XCTAssertGreaterThan(lum, 0.45)
            }
        }
    }
}
