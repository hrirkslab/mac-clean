import AppKit
import ClipboardCore

/// Window that forwards the explorer's Cmd shortcuts, since an accessory app has no main menu to do it.
@MainActor
private final class ExplorerWindow: NSWindow {
    var onFind: () -> Void = {}
    var onCopyItem: () -> Void = {}
    var onCopyPlain: () -> Void = {}
    var onSettings: () -> Void = {}
    var onPinShortcut: (NSEvent) -> Bool = { _ in false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onPinShortcut(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPinShortcut(event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return super.performKeyEquivalent(with: event) }
        if flags == [.command, .shift], key == "c" {
            onCopyPlain()
            return true
        }
        guard flags == .command else { return super.performKeyEquivalent(with: event) }
        let editing = firstResponder is NSText
        switch key {
        case "f":
            onFind()
        case "w":
            close()
        case ",":
            onSettings()
        case "c" where !editing:
            onCopyItem()
        case "c" where editing:
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        case "x" where editing:
            NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
        case "v" where editing:
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
        case "a" where editing:
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
        default:
            return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

/// Table view that forwards Return and Delete; everything else keeps its default behavior.
@MainActor
private final class ExplorerTableView: NSTableView {
    var onReturn: () -> Void = {}
    var onDelete: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onReturn()
        case 51, 117: onDelete()
        default: super.keyDown(with: event)
        }
    }
}

/// One list row: kind icon, preview, pin mark and relative last-used time.
@MainActor
private final class ExplorerRowView: NSTableCellView {
    static let height: CGFloat = 44
    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
    private static let symbols: [ClipKind: String] = [
        .text: "doc.plaintext", .richText: "doc.richtext", .image: "photo", .files: "doc",
    ]

    private let icon = NSImageView()
    private let sourceIcon = NSImageView()
    private let preview = NSTextField(wrappingLabelWithString: "")
    private let pin = NSImageView()
    private let time = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.contentTintColor = .secondaryLabelColor
        sourceIcon.imageScaling = .scaleProportionallyDown
        sourceIcon.setContentHuggingPriority(.required, for: .horizontal)
        sourceIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        preview.maximumNumberOfLines = 1
        preview.lineBreakMode = .byTruncatingTail
        preview.font = .systemFont(ofSize: 12.5)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
        pin.contentTintColor = .secondaryLabelColor
        pin.setContentCompressionResistancePriority(.required, for: .horizontal)
        time.font = .systemFont(ofSize: 10.5)
        time.textColor = .secondaryLabelColor
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [icon, sourceIcon, preview, pin, time] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            sourceIcon.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            sourceIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            sourceIcon.widthAnchor.constraint(equalToConstant: 16),
            sourceIcon.heightAnchor.constraint(equalToConstant: 16),
            preview.leadingAnchor.constraint(equalTo: sourceIcon.trailingAnchor, constant: 6),
            preview.centerYAnchor.constraint(equalTo: centerYAnchor),
            pin.leadingAnchor.constraint(equalTo: preview.trailingAnchor, constant: 6),
            pin.centerYAnchor.constraint(equalTo: centerYAnchor),
            pin.widthAnchor.constraint(equalToConstant: 10),
            time.leadingAnchor.constraint(equalTo: pin.trailingAnchor, constant: 6),
            time.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            time.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(with summary: ClipSummary) {
        icon.image = Self.symbols[summary.kind].flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        if let source = summary.source, let appIcon = source.appIcon {
            sourceIcon.image = appIcon
            sourceIcon.toolTip = source.name
            sourceIcon.setAccessibilityLabel("Copied from \(source.name)")
            sourceIcon.isHidden = false
        } else {
            sourceIcon.image = nil
            sourceIcon.toolTip = nil
            sourceIcon.isHidden = true
        }
        preview.stringValue = summary.preview.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        pin.isHidden = !summary.isPinned
        let now = Date()
        time.stringValue = abs(summary.lastUsedAt.timeIntervalSince(now)) < 1
            ? "Now"
            : Self.formatter.localizedString(for: summary.lastUsedAt, relativeTo: now)
    }
}

/// The Clipboard Explorer: browse, search, filter, pin, copy, export and delete the whole history.
@MainActor
final class ExplorerWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    var pinShortcut = ShortcutSettings.defaults[.pinUnpin]

    var onSettings: () -> Void = {}
    var useLiquidGlass = false {
        didSet { updateWindowMaterial() }
    }
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("ExplorerRow")
    private static let kindFilters: [Set<ClipKind>?] = [nil, [.text, .richText], [.image], [.files]]

    private let store: ClipStore
    private let monitor: PasteboardMonitor
    private var summaries: [ClipSummary] = []
    private var selectedID: Int64?
    private var isReloading = false
    private var searchTask: Task<Void, Never>?

    private let searchField = NSSearchField()
    private let kindControl = NSSegmentedControl(labels: ["All", "Text", "Images", "Files"], trackingMode: .selectOne, target: nil, action: nil)
    private let table = ExplorerTableView()
    private let listScroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "No matching items")
    private let footer = NSTextField(labelWithString: "")
    private let detail = ExplorerDetailView()
    private let searchGlass = makeClipHistoryGlassBackground()
    private let windowMaterial = NSVisualEffectView()

    init(store: ClipStore, monitor: PasteboardMonitor) {
        self.store = store
        self.monitor = monitor
        let window = ExplorerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.title = "Clipboard Explorer"
        window.minSize = NSSize(width: 700, height: 440)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.onFind = { [weak self] in self?.focusSearch() }
        window.onCopyItem = { [weak self] in self?.copySelected() }
        window.onCopyPlain = { [weak self] in self?.copySelected(plainText: true) }
        window.onSettings = { [weak self] in self?.onSettings() }
        window.onPinShortcut = { [weak self] event in
            guard let self, self.pinShortcut.matches(event) else { return false }
            if !event.isARepeat {
                self.flushPendingSearch()
                self.toggleSelectedPin()
            }
            return true
        }
        buildContent(in: window)
        window.initialFirstResponder = searchField
        if !window.setFrameAutosaveName("ClipboardExplorer") {
            window.center()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(historyDidChange), name: .clipHistoryDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateWindowMaterial),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func present() {
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Loading

    @objc private func historyDidChange() {
        if window?.isVisible == true { reload() }
    }

    private func reload() {
        let keep = selectedID
        do {
            summaries = try store.summaries(
                matching: searchField.stringValue,
                kinds: Self.kindFilters[max(kindControl.selectedSegment, 0)]
            )
        } catch {
            NSLog("ClipHistory: could not load explorer items: \(error)")
            summaries = []
        }
        isReloading = true
        defer {
            isReloading = false
            updateSelection()
        }
        table.reloadData()
        listScroll.isHidden = summaries.isEmpty
        emptyLabel.isHidden = !summaries.isEmpty
        let pinned = summaries.filter(\.isPinned).count
        footer.stringValue = (summaries.count == 1 ? "1 item" : "\(summaries.count) items") + (pinned > 0 ? " · \(pinned) pinned" : "")
        if let row = summaries.firstIndex(where: { $0.id == keep }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        } else {
            table.deselectAll(nil)
        }
    }

    private func showDetail() {
        guard let id = selectedID else {
            detail.show(nil)
            return
        }
        do {
            detail.show(try store.item(id: id))
        } catch {
            NSLog("ClipHistory: could not load item: \(error)")
            detail.show(nil)
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { summaries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: nil) as? ExplorerRowView ?? {
            let cell = ExplorerRowView(frame: .zero)
            cell.identifier = Self.cellIdentifier
            return cell
        }()
        cell.configure(with: summaries[row])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isReloading { updateSelection() }
    }

    private func updateSelection() {
        let row = table.selectedRow
        selectedID = summaries.indices.contains(row) ? summaries[row].id : nil
        showDetail()
    }

    // MARK: Actions

    @objc private func filtersChanged() {
        searchTask?.cancel()
        reload()
    }

    @objc private func searchChanged() {
        searchTask?.cancel()
        searchTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            searchTask = nil
            reload()
        }
    }

    private func flushPendingSearch() {
        guard searchTask != nil else { return }
        searchTask?.cancel()
        searchTask = nil
        reload()
    }

    private func focusSearch() {
        window?.makeFirstResponder(searchField)
    }

    private func copySelected(plainText: Bool = false) {
        guard let id = selectedID else { return }
        do {
            if let item = try store.item(id: id) { monitor.copy(item, plainText: plainText) }
        } catch {
            NSLog("ClipHistory: could not copy item: \(error)")
        }
    }

    private func deleteSelected() {
        guard let id = selectedID else { return }
        delete(id: id)
    }

    private func delete(id: Int64) {
        if let row = summaries.firstIndex(where: { $0.id == id }) {
            let next = summaries.indices.contains(row + 1) ? row + 1 : row - 1
            selectedID = summaries.indices.contains(next) ? summaries[next].id : nil
        }
        do {
            try store.delete(id: id)
        } catch {
            NSLog("ClipHistory: could not delete item: \(error)")
        }
        NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
    }

    private func togglePin(_ item: ClipItem) {
        do {
            try store.setPinned(id: item.id, !item.isPinned)
        } catch {
            NSLog("ClipHistory: could not change pin: \(error)")
        }
        NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
    }

    private func toggleSelectedPin() {
        guard let id = selectedID else { return }
        do {
            guard let item = try store.item(id: id) else { return }
            togglePin(item)
        } catch {
            NSLog("ClipHistory: could not load item to change pin: \(error)")
        }
    }

    // MARK: Setup

    private func buildContent(in window: NSWindow) {
        searchField.placeholderString = "Search clipboard history"
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)
        kindControl.selectedSegment = 0
        kindControl.target = self
        kindControl.action = #selector(filtersChanged)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clip"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = ExplorerRowView.height
        table.style = .inset
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.onReturn = { [weak self] in self?.copySelected() }
        table.onDelete = { [weak self] in self?.deleteSelected() }
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true

        emptyLabel.textColor = .secondaryLabelColor
        footer.textColor = .secondaryLabelColor
        footer.font = .systemFont(ofSize: 11)

        detail.onCopy = { [weak self] in self?.monitor.copy($0) }
        detail.onCopyPlain = { [weak self] in self?.monitor.copy($0, plainText: true) }
        detail.onTogglePin = { [weak self] in self?.togglePin($0) }
        detail.onDelete = { [weak self] in self?.delete(id: $0.id) }

        let list = NSVisualEffectView()
        list.material = .sidebar
        list.blendingMode = .withinWindow
        table.backgroundColor = .clear
        listScroll.drawsBackground = false
        kindControl.segmentDistribution = .fillEqually
        searchField.setAccessibilityLabel("Search clipboard history")
        kindControl.setAccessibilityLabel("Filter by clipboard item type")
        let footerSeparator = NSBox()
        footerSeparator.boxType = .separator
        if let searchGlass {
            searchGlass.isHidden = true
            list.addSubview(searchGlass)
        }
        for view in [searchField, kindControl, listScroll, emptyLabel, footerSeparator, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            list.addSubview(view)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: list.topAnchor, constant: 16),
            searchField.leadingAnchor.constraint(equalTo: list.leadingAnchor, constant: 16),
            searchField.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -16),
            kindControl.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            kindControl.leadingAnchor.constraint(equalTo: searchField.leadingAnchor),
            kindControl.trailingAnchor.constraint(equalTo: searchField.trailingAnchor),
            listScroll.topAnchor.constraint(equalTo: kindControl.bottomAnchor, constant: 10),
            listScroll.leadingAnchor.constraint(equalTo: list.leadingAnchor, constant: 4),
            listScroll.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -4),
            listScroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: listScroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: listScroll.centerYAnchor),
            footerSeparator.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            footerSeparator.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            footer.leadingAnchor.constraint(equalTo: list.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: list.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: list.bottomAnchor, constant: -10),
        ])
        if let searchGlass {
            NSLayoutConstraint.activate([
                searchGlass.leadingAnchor.constraint(equalTo: list.leadingAnchor, constant: 7),
                searchGlass.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -7),
                searchGlass.topAnchor.constraint(equalTo: searchField.topAnchor, constant: -8),
                searchGlass.bottomAnchor.constraint(equalTo: kindControl.bottomAnchor, constant: 7),
            ])
        }
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        split.addArrangedSubview(detail)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        detail.widthAnchor.constraint(greaterThanOrEqualToConstant: 340).isActive = true

        let root = NSView()
        window.contentView = root
        windowMaterial.material = .underWindowBackground
        windowMaterial.blendingMode = .behindWindow
        windowMaterial.state = .active
        windowMaterial.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(windowMaterial)
        split.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split)
        let contentTop = (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? root.topAnchor
        NSLayoutConstraint.activate([
            windowMaterial.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            windowMaterial.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            windowMaterial.topAnchor.constraint(equalTo: root.topAnchor),
            windowMaterial.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.topAnchor.constraint(equalTo: contentTop),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        root.layoutSubtreeIfNeeded()
        split.setPosition(320, ofDividerAt: 0)
        updateWindowMaterial()
    }

    @objc private func updateWindowMaterial() {
        guard let window else { return }
        let glassEnabled = searchGlass != nil && useLiquidGlass
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        searchGlass?.isHidden = !glassEnabled
        detail.useLiquidGlass = glassEnabled
        window.titlebarAppearsTransparent = glassEnabled
        window.isOpaque = !glassEnabled
        window.backgroundColor = glassEnabled ? .clear : .windowBackgroundColor
        windowMaterial.isHidden = !glassEnabled
    }
}
