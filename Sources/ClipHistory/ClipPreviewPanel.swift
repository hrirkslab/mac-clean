import AppKit
import ClipboardCore
import Quartz

/// Floating preview shown beside the Ctrl+V list: full text, full image, or a Quick Look view of the first file.
@MainActor
final class ClipPreviewPanel: NSPanel {
    private static let size = NSSize(width: 420, height: 360)
    private static let gap: CGFloat = 8

    private let textScroll = NSTextView.readOnlyScrollView()
    private let imageView = NSImageView()
    private let filesView = NSView()
    private let quickLook = QLPreviewView(frame: .zero, style: .normal)
    private let pathsScroll = NSTextView.readOnlyScrollView()

    override var canBecomeKey: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        buildContent()
    }

    /// Shows `item` and places the panel beside `anchor`, on the left if the right side would leave the screen.
    func show(_ item: ClipItem, beside anchor: NSRect) {
        textScroll.isHidden = item.kind != .text && item.kind != .richText
        imageView.isHidden = item.kind != .image
        filesView.isHidden = item.kind != .files
        let textView = textScroll.documentView as? NSTextView
        switch item.kind {
        case .text:
            textView?.display(item.plainTextContent)
        case .richText:
            textView?.display(item.plainTextContent, attributed: item.richTextContent)
        case .image:
            imageView.image = item.imageContent
        case .files:
            let urls = item.fileURLs
            quickLook?.previewItem = urls.first.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 as NSURL : nil }
            (pathsScroll.documentView as? NSTextView)?.display(urls.map(\.path).joined(separator: "\n"))
        }
        setFrameOrigin(origin(beside: anchor))
        orderFront(nil)
    }

    override func close() {
        quickLook?.previewItem = nil
        super.close()
    }

    private func origin(beside anchor: NSRect) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return anchor.origin }
        let right = anchor.maxX + Self.gap
        let x = right + Self.size.width <= visible.maxX ? right : anchor.minX - Self.gap - Self.size.width
        let y = min(max(anchor.maxY - Self.size.height, visible.minY), visible.maxY - Self.size.height)
        return NSPoint(x: max(x, visible.minX), y: y)
    }

    private func buildContent() {
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        contentView = background

        imageView.imageScaling = .scaleProportionallyDown
        imageView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        imageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        for view in [quickLook, pathsScroll].compactMap({ $0 }) {
            view.translatesAutoresizingMaskIntoConstraints = false
            filesView.addSubview(view)
        }
        var constraints = [
            pathsScroll.leadingAnchor.constraint(equalTo: filesView.leadingAnchor),
            pathsScroll.trailingAnchor.constraint(equalTo: filesView.trailingAnchor),
            pathsScroll.bottomAnchor.constraint(equalTo: filesView.bottomAnchor),
            pathsScroll.heightAnchor.constraint(equalToConstant: 80),
        ]
        if let quickLook {
            constraints += [
                quickLook.topAnchor.constraint(equalTo: filesView.topAnchor),
                quickLook.leadingAnchor.constraint(equalTo: filesView.leadingAnchor),
                quickLook.trailingAnchor.constraint(equalTo: filesView.trailingAnchor),
                quickLook.bottomAnchor.constraint(equalTo: pathsScroll.topAnchor, constant: -8),
            ]
        }
        for view in [textScroll, imageView, filesView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
            constraints += [
                view.topAnchor.constraint(equalTo: background.topAnchor, constant: 12),
                view.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -12),
                view.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
                view.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }
}
