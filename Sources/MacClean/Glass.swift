import AppKit

/// Translucent surfaces for the glass theme.
///
/// On macOS 26 and later these use the system Liquid Glass view. Earlier releases fall back to
/// `NSVisualEffectView` materials, which adapt to light and dark appearance the same way.
@MainActor
enum Glass {
    /// A rounded glass panel wrapping `content`. Use for headers, summaries and control bars.
    static func panel(_ content: NSView, cornerRadius: CGFloat = 16, padding: NSEdgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)) -> NSView {
        let inner = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        inner.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: inner.leadingAnchor, constant: padding.left),
            content.trailingAnchor.constraint(equalTo: inner.trailingAnchor, constant: -padding.right),
            content.topAnchor.constraint(equalTo: inner.topAnchor, constant: padding.top),
            content.bottomAnchor.constraint(equalTo: inner.bottomAnchor, constant: -padding.bottom),
        ])
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            glass.contentView = inner
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .followsWindowActiveState
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        inner.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(inner)
        pin(inner, to: effect)
        return effect
    }

    /// A rounded surface for long result lists. It stays more opaque than glass so rows keep
    /// full text contrast, while still picking up the window's tint.
    static func contentSurface(_ content: NSView, cornerRadius: CGFloat = 14) -> NSView {
        let effect = NSVisualEffectView()
        effect.material = .contentBackground
        effect.blendingMode = .withinWindow
        effect.state = .followsWindowActiveState
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        pin(content, to: effect)
        return effect
    }

    static func pin(_ view: NSView, to container: NSView, inset: CGFloat = 0) {
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -inset),
        ])
    }
}

/// The window backdrop behind the content area: the system window material with a faint
/// accent wash, so glass panels have something to refract in both light and dark mode.
final class GlassBackdropView: NSView {
    private let effect = NSVisualEffectView()
    private let wash = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .followsWindowActiveState
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        Glass.pin(effect, to: self)
        wantsLayer = true
        let overlay = NSView()
        overlay.wantsLayer = true
        overlay.layer?.addSublayer(wash)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        Glass.pin(overlay, to: self)
        wash.startPoint = CGPoint(x: 0, y: 1)
        wash.endPoint = CGPoint(x: 1, y: 0)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wash.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let accent = NSColor.controlAccentColor
            let teal = NSColor.systemTeal
            wash.colors = [
                accent.withAlphaComponent(dark ? 0.16 : 0.10).cgColor,
                NSColor.clear.cgColor,
                teal.withAlphaComponent(dark ? 0.12 : 0.08).cgColor,
            ]
            wash.locations = [0, 0.55, 1]
        }
    }
}

/// Shared header and label styling for section pages.
@MainActor
enum SectionStyle {
    static func header(_ title: String, subtitle: String) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = .labelColor
        let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        subtitleLabel.font = .systemFont(ofSize: 12.5)
        subtitleLabel.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [titleLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return stack
    }

    static func status(_ label: NSTextField) {
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
    }

    static func secondary(_ label: NSTextField) {
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
    }

    /// Pins a page's root stack to its view with the standard margins.
    static func install(_ root: NSStackView, in view: NSView) {
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
        ])
    }

    static func button(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .push
        button.controlSize = .regular
        if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            button.image = image
            button.imagePosition = .imageLeading
        }
        return button
    }

    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}
