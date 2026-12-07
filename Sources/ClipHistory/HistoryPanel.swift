import AppKit
import ClipboardCore

/// List that never takes keyboard focus, so typing always goes to the search field.
@MainActor
private final class ListTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

/// One row: number badge, preview (text, thumbnail or file names), pin mark and relative time.
@MainActor
private final class ClipRowView: NSTableCellView {
    static let height: CGFloat = 44
    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private let badge = NSTextField(labelWithString: "")
    private let thumbnail = NSImageView()
    private let preview = NSTextField(wrappingLabelWithString: "")
    private let pin = NSImageView()
    private let shortcut = NSTextField(labelWithString: "")
    private let sourceIcon = NSImageView()
    private let time = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        badge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        badge.textColor = .secondaryLabelColor
        badge.alignment = .center
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        sourceIcon.imageScaling = .scaleProportionallyDown
        sourceIcon.setContentHuggingPriority(.required, for: .horizontal)
        sourceIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        preview.maximumNumberOfLines = 2
        preview.lineBreakMode = .byTruncatingTail
        preview.font = .systemFont(ofSize: 12)
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
        pin.contentTintColor = .secondaryLabelColor
        pin.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcut.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        shortcut.textColor = .secondaryLabelColor
        shortcut.setContentCompressionResistancePriority(.required, for: .horizontal)
        time.font = .systemFont(ofSize: 10)
        time.textColor = .secondaryLabelColor
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [badge, thumbnail, sourceIcon, preview, pin, shortcut, time] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 16),
            thumbnail.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6),
            thumbnail.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbnail.widthAnchor.constraint(equalToConstant: 36),
            thumbnail.heightAnchor.constraint(equalToConstant: 36),
            sourceIcon.leadingAnchor.constraint(equalTo: thumbnail.trailingAnchor, constant: 7),
            sourceIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            sourceIcon.widthAnchor.constraint(equalToConstant: 16),
            sourceIcon.heightAnchor.constraint(equalToConstant: 16),
            preview.leadingAnchor.constraint(equalTo: sourceIcon.trailingAnchor, constant: 7),
            preview.centerYAnchor.constraint(equalTo: centerYAnchor),
            pin.leadingAnchor.constraint(equalTo: preview.trailingAnchor, constant: 6),
            pin.centerYAnchor.constraint(equalTo: centerYAnchor),
            pin.widthAnchor.constraint(equalToConstant: 10),
            shortcut.leadingAnchor.constraint(equalTo: pin.trailingAnchor, constant: 3),
            shortcut.centerYAnchor.constraint(equalTo: centerYAnchor),
            time.leadingAnchor.constraint(equalTo: shortcut.trailingAnchor, constant: 6),
            time.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            time.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// `favorite` is the item's place among pinned items (0-based) when it has a Ctrl+1–9 shortcut.
    func configure(with item: ClipSummary, row: Int, favorite: Int?) {
        pin.isHidden = !item.isPinned
        shortcut.stringValue = favorite.map { "⌃\($0 + 1)" } ?? ""
        badge.stringValue = row < 9 ? String(row + 1) : ""
        time.stringValue = Self.formatter.localizedString(for: item.lastUsedAt, relativeTo: Date())
        if let source = item.source, let appIcon = source.appIcon {
            sourceIcon.image = appIcon
            sourceIcon.toolTip = source.name
            sourceIcon.setAccessibilityLabel("Copied from \(source.name)")
            sourceIcon.isHidden = false
        } else {
            sourceIcon.image = nil
            sourceIcon.toolTip = nil
            sourceIcon.isHidden = true
        }
        switch item.kind {
        case .image:
            thumbnail.image = item.thumbnail.flatMap(NSImage.init(data:))
            preview.stringValue = item.preview
        case .files:
            thumbnail.image = NSImage(systemSymbolName: "doc", accessibilityDescription: "File")
            thumbnail.contentTintColor = .secondaryLabelColor
            preview.stringValue = item.preview
        case .text, .richText:
            thumbnail.image = nil
            preview.stringValue = item.preview
        }
        thumbnail.isHidden = thumbnail.image == nil
    }
}

/// The two lists the panel switches between.
enum HistoryList: Int {
    case recent, pinned
}

@MainActor
final class HistoryPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    var pinShortcut = ShortcutSettings.defaults[.pinUnpin] {
        didSet { updateHint() }
    }
    var onOpenExplorer: () -> Void = {}

    private static let width: CGFloat = 360
    private static let maxListHeight: CGFloat = 400
    private static let emptyListHeight: CGFloat = 60
    private static let searchHeight: CGFloat = 44
    private static let hintHeight: CGFloat = 26

    var loadItems: (String, HistoryList) -> [ClipSummary] = { _, _ in [] }
    /// Pinned items in their stable Ctrl+1–9 order.
    var loadFavorites: () -> [ClipSummary] = { [] }
    var loadItem: (Int64) -> ClipItem? = { _ in nil }
    var onChoose: (ClipSummary, _ plainText: Bool) -> Void = { _, _ in }
    var onDelete: (ClipSummary) -> Void = { _ in }
    var onTogglePin: (ClipSummary) -> Void = { _ in }

    private var items: [ClipSummary] = []
    private var favorites: [ClipSummary] = []
    private var list: HistoryList = .recent
    private let listPicker = NSSegmentedControl(labels: ["Recent", "Pinned"], trackingMode: .selectOne, target: nil, action: nil)
    private var searchTask: Task<Void, Never>?
    private let searchField = NSSearchField()
    private let table = ListTableView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let openExplorerButton = NSButton(
        title: "Explorer",
        image: NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil) ?? NSImage(),
        target: nil,
        action: nil
    )
    private let preview = ClipPreviewPanel()

    private var query: String { searchField.stringValue }

    override var canBecomeKey: Bool { true }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.searchHeight + Self.emptyListHeight + Self.hintHeight),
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
        updateHint()
    }

    /// Loads `list` and shows the panel near the mouse pointer. Called while open, it switches to `list` instead.
    func present(_ list: HistoryList = .recent) {
        searchTask?.cancel()
        searchTask = nil
        if isVisible {
            show(list)
            return
        }
        searchField.stringValue = ""
        self.list = list
        listPicker.selectedSegment = list.rawValue
        reload()
        setFrameOrigin(origin(for: frame.size))
        makeKeyAndOrderFront(nil)
        makeFirstResponder(searchField)
    }

    /// Re-queries with the current search text and resizes around the top edge, selecting the item with `id`
    /// if it is still listed, otherwise the row nearest `row`.
    private func reload(keepingRow row: Int = 0, selecting id: Int64? = nil) {
        items = loadItems(query, list)
        favorites = loadFavorites()
        table.reloadData()
        emptyLabel.stringValue = !query.isEmpty ? "No matches"
            : list == .pinned ? "Nothing pinned yet. Press \(pinShortcut.title) on an item." : "Nothing copied yet"
        emptyLabel.isHidden = !items.isEmpty
        scrollView.isHidden = items.isEmpty
        let listHeight = items.isEmpty ? Self.emptyListHeight : min(CGFloat(items.count) * ClipRowView.height, Self.maxListHeight)
        let top = frame.maxY
        setContentSize(NSSize(width: Self.width, height: listHeight + Self.searchHeight + Self.hintHeight))
        setFrameOrigin(NSPoint(x: frame.minX, y: top - frame.height))
        guard !items.isEmpty else {
            preview.close()
            return
        }
        let selected = id.flatMap { id in items.firstIndex { $0.id == id } } ?? min(row, items.count - 1)
        table.selectRowIndexes([selected], byExtendingSelection: false)
        table.scrollRowToVisible(selected)
    }

    override func resignKey() {
        super.resignKey()
        close()
    }

    override func close() {
        preview.close()
        super.close()
    }

    // MARK: Keyboard

    /// The search field keeps keyboard focus; the panel's own shortcuts are taken before it sees the key.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handle(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, pinShortcut.matches(event) {
            consumePinShortcut(event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func handle(_ event: NSEvent) -> Bool {
        if pinShortcut.matches(event) {
            consumePinShortcut(event)
            return true
        }
        let flags = event.modifierFlags.intersection([.shift, .option, .command, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch event.keyCode {
        // ← → switch lists while the search is empty (with text they move the cursor); Tab switches any time.
        case 123 where flags.isEmpty && query.isEmpty, 124 where flags.isEmpty && query.isEmpty, 48:
            show(list == .recent ? .pinned : .recent)
            return true
        case 125 where flags.isEmpty:
            flushPendingSearch()
            moveSelection(by: 1)
            return true
        case 126 where flags.isEmpty:
            flushPendingSearch()
            moveSelection(by: -1)
            return true
        case 36, 76:
            guard !event.isARepeat else { return true }
            flushPendingSearch()
            choose(row: table.selectedRow, plainText: flags.contains(.shift))
            return true
        case 53:
            if query.isEmpty {
                close()
            } else {
                searchField.stringValue = ""
                searchTask?.cancel()
                searchTask = nil
                reload()
            }
            return true
        // Cmd+Delete removes the selected item, as in Finder; plain Backspace only ever edits the search.
        case 51 where flags == .command, 117 where flags == .command:
            guard !event.isARepeat else { return true }
            flushPendingSearch()
            deleteSelected()
            return true
        case 49 where flags.isEmpty && query.isEmpty:
            guard !event.isARepeat else { return true }
            togglePreview()
            return true
        default:
            break
        }
        // Cmd+1–9 paste that row and Ctrl+1–9 that pinned item; adding Option pastes plain text.
        // Plain digits are typed into the search. Digits are matched by key so other layouts work too.
        if let digit = Self.digitKeys[event.keyCode] {
            let plainText = flags.contains(.option)
            switch flags.subtracting(.option) {
            case .command:
                guard !event.isARepeat else { return true }
                flushPendingSearch()
                choose(row: digit - 1, plainText: plainText)
                return true
            case .control:
                guard !event.isARepeat else { return true }
                chooseFavorite(digit - 1, plainText: plainText)
                return true
            default:
                break
            }
        }
        if flags == .command {
            switch key {
            case "y": flushPendingSearch(); togglePreview()
            case "a": NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
            case "c": NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
            case "x": NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
            case "v": NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
            default: return false
            }
            return true
        }
        return false
    }

    private func consumePinShortcut(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        flushPendingSearch()
        togglePinSelected()
    }

    private func show(_ newList: HistoryList) {
        guard newList != list else { return }
        flushPendingSearch()
        list = newList
        listPicker.selectedSegment = newList.rawValue
        reload()
    }

    @objc private func listPicked() {
        show(HistoryList(rawValue: listPicker.selectedSegment) ?? .recent)
        makeFirstResponder(searchField)
    }

    /// Runs a debounced search now, so a key pressed right after typing acts on the matching list.
    private func flushPendingSearch() {
        guard let task = searchTask else { return }
        task.cancel()
        searchTask = nil
        reload()
    }

    private func updateHint() {
        let modifiers = pinShortcut.menuModifiers
        let glyphs = (modifiers.contains(.control) ? "⌃" : "")
            + (modifiers.contains(.option) ? "⌥" : "")
            + (modifiers.contains(.shift) ? "⇧" : "")
            + (modifiers.contains(.command) ? "⌘" : "")
        let pinLabel = glyphs + pinShortcut.keyLabel
        hint.stringValue = "←→ list · ↩ paste · ⇧↩ plain · ⌘1–9 row · ⌃1–9 pinned · \(pinLabel) pin"
        emptyLabel.stringValue = list == .pinned ? "Nothing pinned yet. Press \(pinShortcut.title) on an item." : "Nothing copied yet"
    }

    private func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let row = min(max(table.selectedRow + delta, 0), items.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    // MARK: Preview

    private func togglePreview() {
        if preview.isVisible {
            preview.close()
        } else {
            showPreview()
        }
    }

    /// Loads the selected item (only the one being previewed) and shows it beside the list.
    private func showPreview() {
        let row = table.selectedRow
        guard items.indices.contains(row), let item = loadItem(items[row].id) else {
            preview.close()
            return
        }
        preview.show(item, beside: frame)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: nil) as? ClipRowView ?? {
            let cell = ClipRowView(frame: .zero)
            cell.identifier = Self.cellIdentifier
            return cell
        }()
        let id = items[row].id
        cell.configure(with: items[row], row: row, favorite: favorites.firstIndex { $0.id == id })
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if preview.isVisible { showPreview() }
    }

    private static let cellIdentifier = NSUserInterfaceItemIdentifier("ClipRow")

    // MARK: Setup and actions

    private func buildContent() {
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        contentView = background

        searchField.placeholderString = "Type to search"
        searchField.sendsSearchStringImmediately = true
        searchField.focusRingType = .none
        searchField.target = self
        searchField.action = #selector(searchChanged)
        listPicker.target = self
        listPicker.action = #selector(listPicked)
        listPicker.selectedSegment = 0
        listPicker.controlSize = .small
        listPicker.refusesFirstResponder = true
        listPicker.setContentCompressionResistancePriority(.required, for: .horizontal)
        openExplorerButton.target = self
        openExplorerButton.action = #selector(openExplorer)
        openExplorerButton.bezelStyle = .toolbar
        openExplorerButton.controlSize = .small
        openExplorerButton.imagePosition = .imageLeading
        openExplorerButton.toolTip = "Open Clipboard Explorer"
        openExplorerButton.setAccessibilityLabel("Open Clipboard Explorer")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clip"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = ClipRowView.height
        table.backgroundColor = .clear
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(chooseClickedRow)

        scrollView.documentView = table
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 10)
        hint.alignment = .center
        for view in [searchField, listPicker, openExplorerButton, scrollView, emptyLabel, hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: background.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
            listPicker.leadingAnchor.constraint(equalTo: searchField.trailingAnchor, constant: 8),
            listPicker.trailingAnchor.constraint(equalTo: openExplorerButton.leadingAnchor, constant: -5),
            openExplorerButton.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -8),
            openExplorerButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            listPicker.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            scrollView.topAnchor.constraint(equalTo: background.topAnchor, constant: Self.searchHeight),
            scrollView.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -Self.hintHeight),
            scrollView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            hint.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
            hint.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
            hint.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -6),
        ])
    }

    @objc private func openExplorer() {
        close()
        onOpenExplorer()
    }

    @objc private func searchChanged() {
        searchTask?.cancel()
        searchTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
            searchTask = nil
            reload()
        }
    }

    @objc private func chooseClickedRow() {
        choose(row: table.clickedRow, plainText: false)
    }

    /// Key codes of the 1–9 keys on the main row, by their position rather than the character they type.
    private static let digitKeys: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]

    private func chooseFavorite(_ index: Int, plainText: Bool) {
        guard favorites.indices.contains(index) else { return }
        let item = favorites[index]
        close()
        onChoose(item, plainText)
    }

    private func choose(row: Int, plainText: Bool) {
        guard items.indices.contains(row) else { return }
        let item = items[row]
        close()
        onChoose(item, plainText)
    }

    private func deleteSelected() {
        let row = table.selectedRow
        guard items.indices.contains(row) else { return }
        onDelete(items[row])
        reload(keepingRow: row)
        if items.isEmpty { close() }
    }

    private func togglePinSelected() {
        let row = table.selectedRow
        guard items.indices.contains(row) else { return }
        let item = items[row]
        onTogglePin(item)
        reload(keepingRow: row, selecting: item.id)
    }

    private func origin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return mouse }
        let x = min(max(mouse.x, visible.minX), visible.maxX - size.width)
        let y = min(max(mouse.y - size.height, visible.minY), visible.maxY - size.height)
        return NSPoint(x: x, y: y)
    }
}
