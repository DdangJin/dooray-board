import AppKit

@MainActor
final class BannerActionTagView: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        // The enclosing summary speaks both the tag and the text as one phrase.
        setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        label.textColor = .white
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let size = label.intrinsicContentSize
        return NSSize(width: ceil(size.width) + 12, height: ceil(size.height) + 2)
    }

    override func layout() {
        super.layout()
        let content = bounds.insetBy(dx: 6, dy: 1)
        label.frame = content.isNull ? .zero : content
    }

    func configure(_ tag: String?, scale: CGFloat, highContrast: Bool) {
        isHidden = tag == nil
        label.stringValue = tag ?? ""
        guard let tag else { return }
        label.font = .systemFont(ofSize: round(10 * scale), weight: .semibold)
        let tint: NSColor = switch tag {
        case "일정 변경": .systemBlue
        case "완료": .systemGreen
        case "장애 대응": .systemRed
        default: .systemOrange
        }
        layer?.backgroundColor = tint.blended(withFraction: highContrast ? 0.66 : 0.51, of: .black)?.cgColor
        layer?.borderColor = tint.cgColor
        layer?.borderWidth = highContrast ? 1.5 : 0.5
        invalidateIntrinsicContentSize()
    }
}
