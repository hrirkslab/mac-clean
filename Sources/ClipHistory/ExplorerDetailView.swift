import AppKit
import ClipboardCore
import UniformTypeIdentifiers

/// Right-hand pane of the explorer: full content of one item, its metadata and the action buttons.
@MainActor
final class ExplorerDetailView: NSView {
    var useLiquidGlass = false {
        didSet { updateMaterials() }
    }

    var onCopy: (ClipItem) -> Void = { _ in }
    var onCopyPlain: (ClipItem) -> Void = { _ in }
    var onTogglePin: (ClipItem) -> Void = { _ in }
    var onDelete: (ClipItem) -> Void = { _ in }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private var item: ClipItem?
    private let placeholder = NSTextField(labelWithString: "Select an item")
    private let content = NSStackView()
    private let heading = NSTextField(labelWithString: "")
    private let textScroll = NSTextView.readOnlyScrollView()
    private let imageView = NSImageView()
    private let imageSize = NSTextField(labelWithString: "")
    private let revealButton = NSButton(title: "Reveal in Finder", target: nil, action: nil)
    private let filesNote = NSTextField(labelWithString: "")
    private let filesBar = NSStackView()
    private let metadata = NSTextField(wrappingLabelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let pinButton = NSButton(title: "Pin", target: nil, action: nil)
    private let actionsButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let actionGlass = makeClipHistoryGlassBackground()
    private let copyPlainItem = NSMenuItem(title: "Copy as Plain Text", action: #selector(copyItemAsPlainText), keyEquivalent: "")
    private let exportMenuItem = NSMenuItem(title: "Export…", action: #selector(exportItem), keyEquivalent: "")
    private let deleteMenuItem = NSMenuItem(title: "Delete", action: #selector(deleteItem), keyEquivalent: "")
    private var fileURLs: [URL] = []

    private var textView: NSTextView? { textScroll.documentView as? NSTextView }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildContent()
        show(nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMaterials()
    }

    func show(_ item: ClipItem?) {
        let sameContent = self.item?.id == item?.id && self.item?.createdAt == item?.createdAt
        self.item = item
        placeholder.isHidden = item != nil
        content.isHidden = item == nil
        updateMaterials()
        guard let item else { return }
        let isImage = item.kind == .image
        textScroll.isHidden = isImage
        imageView.isHidden = !isImage
        imageSize.isHidden = !isImage
        filesBar.isHidden = item.kind != .files
        if !sameContent {
            switch item.kind {
            case .text:
                heading.stringValue = "Text"
                textView?.display(item.plainTextContent)
            case .richText:
                heading.stringValue = "Formatted Text"
                textView?.display(item.plainTextContent, attributed: item.richTextContent)
            case .image:
                heading.stringValue = "Image"
                showImage(item)
            case .files:
                heading.stringValue = "Files"
                showFiles(item)
            }
        }
        metadata.stringValue = [
            item.source.map { "Last known source: \($0.name)" },
            "First copied \(Self.dateFormatter.string(from: item.createdAt))",
            "Last used \(Self.relativeFormatter.localizedString(for: item.lastUsedAt, relativeTo: Date()))",
            ByteCountFormatter.string(fromByteCount: Int64(item.payloads.values.reduce(0) { $0 + $1.count }), countStyle: .file),
        ].compactMap { $0 }.joined(separator: " · ")
        copyPlainItem.isEnabled = item.kind == .text || item.kind == .richText
        pinButton.title = item.isPinned ? "Unpin" : "Pin"
        exportMenuItem.isEnabled = item.kind != .files
    }

    // MARK: Content

    private func showImage(_ item: ClipItem) {
        let image = item.imageContent
        imageView.image = image
        if let rep = image?.representations.first, rep.pixelsWide > 0 {
            imageSize.stringValue = "\(rep.pixelsWide)×\(rep.pixelsHigh)"
        } else {
            imageSize.stringValue = ""
        }
    }

    private func showFiles(_ item: ClipItem) {
        let urls = item.fileURLs
        fileURLs = urls
        textView?.display(urls.map(\.path).joined(separator: "\n"))
        let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }.count
        filesNote.stringValue = switch missing {
        case 0: ""
        case 1: "1 file no longer exists"
        default: "\(missing) files no longer exist"
        }
        filesNote.isHidden = missing == 0
        revealButton.isEnabled = missing < urls.count
    }

    // MARK: Actions

    @objc private func copyItem() {
        if let item { onCopy(item) }
    }

    @objc private func copyItemAsPlainText() {
        if let item { onCopyPlain(item) }
    }

    @objc private func togglePin() {
        if let item { onTogglePin(item) }
    }

    @objc private func deleteItem() {
        if let item { onDelete(item) }
    }

    @objc private func revealFiles() {
        let existing = fileURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(existing)
    }

    @objc private func exportItem() {
        guard let item, let window, let export = exportContent(for: item) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [export.type]
        panel.nameFieldStringValue = "Clipboard.\(export.type.preferredFilenameExtension ?? "dat")"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try export.data.write(to: url)
            } catch {
                NSLog("ClipHistory: could not export item: \(error)")
                NSAlert(error: error).beginSheetModal(for: window)
            }
        }
    }

    private func exportContent(for item: ClipItem) -> (data: Data, type: UTType)? {
        switch item.kind {
        case .text:
            return item.payloads["public.utf8-plain-text"].map { ($0, .plainText) }
        case .richText:
            return item.payloads["public.rtf"].map { ($0, .rtf) }
        case .image:
            if let png = item.payloads["public.png"] { return (png, .png) }
            let converted = item.payloads["public.tiff"]
                .flatMap(NSBitmapImageRep.init(data:))
                .flatMap { $0.representation(using: .png, properties: [:]) }
            return converted.map { ($0, .png) }
        case .files:
            return nil
        }
    }

    // MARK: Setup

    private func buildContent() {
        placeholder.textColor = .secondaryLabelColor
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)

        textScroll.borderType = .noBorder
        textScroll.drawsBackground = true
        textScroll.backgroundColor = .textBackgroundColor
        textScroll.wantsLayer = true
        textScroll.layer?.cornerRadius = 8
        textScroll.layer?.masksToBounds = true
        textScroll.setContentHuggingPriority(.init(1), for: .vertical)
        textView?.textContainerInset = NSSize(width: 14, height: 14)

        imageView.imageScaling = .scaleProportionallyDown
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        imageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        imageSize.textColor = .secondaryLabelColor

        revealButton.target = self
        revealButton.action = #selector(revealFiles)
        filesNote.textColor = .secondaryLabelColor
        filesBar.orientation = .horizontal
        filesBar.spacing = 12
        filesBar.setViews([revealButton, filesNote], in: .leading)

        metadata.textColor = .secondaryLabelColor
        metadata.font = .systemFont(ofSize: 11)
        metadata.setContentHuggingPriority(.required, for: .vertical)

        copyButton.target = self
        copyButton.action = #selector(copyItem)
        copyButton.bezelStyle = .rounded
        copyButton.bezelColor = .controlAccentColor
        copyButton.toolTip = "Copy the selected item (Command+C)"
        pinButton.target = self
        pinButton.action = #selector(togglePin)
        pinButton.bezelStyle = .rounded
        actionsButton.bezelStyle = .rounded
        actionsButton.addItem(withTitle: "Actions")
        if let menu = actionsButton.menu {
            menu.autoenablesItems = false
            for item in [copyPlainItem, exportMenuItem, deleteMenuItem] {
                item.target = self
                if item === deleteMenuItem { menu.addItem(.separator()) }
                menu.addItem(item)
            }
        }
        let buttons = NSStackView()
        buttons.setViews([pinButton, actionsButton], in: .leading)
        buttons.setViews([copyButton], in: .trailing)
        buttons.alignment = .centerY
        buttons.spacing = 8
        heading.font = .systemFont(ofSize: 19, weight: .semibold)

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        let fullWidth: [NSView] = [heading, metadata, textScroll, imageView, buttons]
        for view in [heading, metadata, textScroll, imageView, imageSize, filesBar, buttons] {
            content.addArrangedSubview(view)
        }
        content.setCustomSpacing(4, after: heading)
        addSubview(content)
        if let actionGlass {
            actionGlass.isHidden = true
            addSubview(actionGlass, positioned: .below, relativeTo: content)
            NSLayoutConstraint.activate([
                actionGlass.leadingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -8),
                actionGlass.trailingAnchor.constraint(equalTo: buttons.trailingAnchor, constant: 8),
                actionGlass.topAnchor.constraint(equalTo: buttons.topAnchor, constant: -6),
                actionGlass.bottomAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 6),
            ])
        }

        var constraints = [
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ]
        constraints += fullWidth.map { $0.widthAnchor.constraint(equalTo: content.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    private func updateMaterials() {
        actionGlass?.isHidden = !useLiquidGlass || item == nil
        let translucentPreview = useLiquidGlass && item?.kind != .richText
        effectiveAppearance.performAsCurrentDrawingAppearance {
            textScroll.backgroundColor = translucentPreview
                ? NSColor.textBackgroundColor.withAlphaComponent(0.55)
                : .textBackgroundColor
        }
        textView?.drawsBackground = !translucentPreview
    }
}
