import AppKit
import MacCleanCore
import Quartz

enum ResultsViewMode: Int {
    case list, grid

    private static let key = "ResultsViewMode"
    static var current: ResultsViewMode {
        get { ResultsViewMode(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .list }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// What a result looks like in the grid and what its context menu can act on.
struct ResultItem {
    var title: String
    var subtitle: String
    var detail: String
    var url: URL?
    var isChecked: Bool?
    var checkEnabled = true
    var badge: String?
    var badgeIsError = false
    var symbol: String?
    /// Size counted in the selection summary; leave nil when the row has no size.
    var bytes: Int64?
}

enum BulkSelection { case all, none, invert }

/// Count and total size of what is checked (checkbox pages) or selected (other pages).
struct SelectionTotals: Equatable {
    var count = 0
    var bytes: Int64 = 0
    var hasBytes = false

    /// "3 selected · 1.2 GB", or "Nothing selected".
    var text: String {
        guard count > 0 else { return "Nothing selected" }
        var text = "\(count.formatted()) selected"
        if hasBytes { text += " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        return text
    }
}

/// A label that shows a browser's `SelectionTotals`, kept current on every selection, check or bulk change.
@MainActor
final class SelectionSummaryLabel: NSTextField {
    private weak var browser: ResultsBrowser?

    convenience init(browser: ResultsBrowser) {
        self.init(labelWithString: "Nothing selected")
        font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        textColor = .secondaryLabelColor
        lineBreakMode = .byTruncatingTail
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.browser = browser
        browser.addSelectionObserver { [weak self] in self?.refresh() }
    }

    func refresh() {
        guard let browser else { return }
        stringValue = browser.selectionTotals.text
    }
}

enum TrashAvailability {
    case available
    case unavailable(String)
}

@MainActor
protocol ResultsBrowserDelegate: AnyObject {
    func resultCount(in browser: ResultsBrowser) -> Int
    func resultItem(in browser: ResultsBrowser, at index: Int) -> ResultItem
    func resultsBrowser(_ browser: ResultsBrowser, activate index: Int)
    func resultsBrowser(_ browser: ResultsBrowser, toggleCheckAt index: Int)
    func trashAvailability(in browser: ResultsBrowser, at index: Int) -> TrashAvailability
    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash index: Int)
    /// Pages that trash every selected row return true and implement `moveToTrash indexes`.
    var supportsMultiTrash: Bool { get }
    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash indexes: IndexSet)
    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem]
    /// Pages with checkboxes handle Select All / None / Invert on their checks and return true.
    func resultsBrowser(_ browser: ResultsBrowser, bulk: BulkSelection) -> Bool
}

extension ResultsBrowserDelegate {
    func resultsBrowser(_ browser: ResultsBrowser, activate index: Int) {}
    func resultsBrowser(_ browser: ResultsBrowser, toggleCheckAt index: Int) {}
    func trashAvailability(in browser: ResultsBrowser, at index: Int) -> TrashAvailability {
        .unavailable("Mac Clean only moves items to Trash from Junk Caches and Developer build outputs, where it rechecks them first.")
    }
    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash index: Int) {}
    var supportsMultiTrash: Bool { false }
    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash indexes: IndexSet) {}
    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem] { [] }
    func resultsBrowser(_ browser: ResultsBrowser, bulk: BulkSelection) -> Bool { false }
}

/// A results area that shows the same rows as a list (`NSTableView`) or a grid (`NSCollectionView`).
///
/// The owner configures `tableView` columns and is its data source and delegate, as before. The
/// table selection is the source of truth: selecting in the grid selects the same table row, so
/// existing selection handling keeps working in both modes. Both views reuse their cells.
@MainActor
final class ResultsBrowser: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate, NSMenuDelegate {
    weak var delegate: ResultsBrowserDelegate?
    let tableView = ResultsTableView()
    let collectionView = ResultsCollectionView()
    private let tableScroll = NSScrollView()
    private let gridScroll = NSScrollView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private var syncing = false
    private var contextIndex: Int?

    var emptyMessage = "No results yet." { didSet { updateEmptyState() } }
    private var selectionObservers: [() -> Void] = []

    func addSelectionObserver(_ observer: @escaping () -> Void) { selectionObservers.append(observer) }
    private func notifySelectionObservers() { selectionObservers.forEach { $0() } }

    /// Checked rows when the page has checkboxes, otherwise the selected rows, among the rows shown.
    var selectionTotals: SelectionTotals {
        guard let delegate else { return SelectionTotals() }
        let count = delegate.resultCount(in: self)
        var totals = SelectionTotals()
        var hasCheckboxes = false
        var checked = [ResultItem]()
        for index in 0..<count {
            let item = delegate.resultItem(in: self, at: index)
            if let isChecked = item.isChecked { hasCheckboxes = true; if isChecked { checked.append(item) } }
        }
        let items = hasCheckboxes ? checked : selectedIndexes.filter { $0 < count }.map { delegate.resultItem(in: self, at: $0) }
        for item in items {
            totals.count += 1
            if let bytes = item.bytes {
                totals.hasBytes = true
                let (sum, overflow) = totals.bytes.addingReportingOverflow(bytes)
                totals.bytes = overflow ? Int64.max : sum
            }
        }
        return totals
    }

    var mode: ResultsViewMode = ResultsViewMode.current {
        didSet { applyMode() }
    }

    var selectedIndex: Int? {
        let row = tableView.selectedRow
        return row >= 0 ? row : nil
    }

    var selectedIndexes: IndexSet { tableView.selectedRowIndexes }

    var selectedURL: URL? {
        guard let index = selectedIndex, let delegate, index < delegate.resultCount(in: self) else { return nil }
        return delegate.resultItem(in: self, at: index).url
    }

    var selectedURLs: [URL] {
        guard let delegate else { return [] }
        let count = delegate.resultCount(in: self)
        return selectedIndexes.filter { $0 < count }.compactMap { delegate.resultItem(in: self, at: $0).url }
    }

    /// Select All / None / Invert. Checkbox pages act on their checks for the rows shown;
    /// other pages change the row selection.
    func applyBulk(_ operation: BulkSelection) {
        if delegate?.resultsBrowser(self, bulk: operation) == true {
            reloadData()
            return
        }
        let count = delegate?.resultCount(in: self) ?? 0
        switch operation {
        case .all: tableView.selectRowIndexes(IndexSet(0..<count), byExtendingSelection: false)
        case .none: tableView.deselectAll(nil)
        case .invert:
            let current = tableView.selectedRowIndexes
            tableView.selectRowIndexes(IndexSet(0..<count).subtracting(current), byExtendingSelection: false)
        }
    }

    init() {
        super.init(frame: .zero)
        configureTable()
        configureGrid()
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(tableSelectionChanged),
                                               name: NSTableView.selectionDidChangeNotification, object: tableView)
        applyMode()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func configureTable() {
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.drawsBackground = false
        tableScroll.borderType = .noBorder
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.menu = makeContextMenu()
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tableScroll)
        Glass.pin(tableScroll, to: self)
    }

    private func configureGrid() {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 176, height: 156)
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ResultGridItem.self, forItemWithIdentifier: ResultGridItem.identifier)
        collectionView.menu = makeContextMenu()
        collectionView.onActivate = { [weak self] index in
            guard let self else { return }
            self.delegate?.resultsBrowser(self, activate: index)
        }
        gridScroll.documentView = collectionView
        gridScroll.hasVerticalScroller = true
        gridScroll.autohidesScrollers = true
        gridScroll.drawsBackground = false
        gridScroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gridScroll)
        Glass.pin(gridScroll, to: self)
    }

    func reloadData() {
        tableView.reloadData()
        if mode == .grid { collectionView.reloadData() }
        syncGridSelection()
        updateEmptyState()
        notifySelectionObservers()
    }

    /// Refreshes one row in both presentations without resetting scroll position.
    func reloadItem(at index: Int) {
        guard index >= 0, index < tableView.numberOfRows else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(0..<tableView.numberOfColumns))
        if mode == .grid {
            collectionView.reloadItems(at: [IndexPath(item: index, section: 0)])
            syncGridSelection()
        }
        notifySelectionObservers()
    }

    func focus() {
        window?.makeFirstResponder(mode == .grid ? collectionView : tableView)
    }

    private func applyMode() {
        tableScroll.isHidden = mode != .list
        gridScroll.isHidden = mode != .grid
        if mode == .grid { collectionView.reloadData() }
        syncGridSelection()
        updateEmptyState()
        if let index = selectedIndex {
            if mode == .grid { collectionView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .nearestHorizontalEdge) }
            else { tableView.scrollRowToVisible(index) }
        }
        if window?.firstResponder === tableView || window?.firstResponder === collectionView { focus() }
    }

    private func updateEmptyState() {
        let count = delegate?.resultCount(in: self) ?? 0
        emptyLabel.stringValue = emptyMessage
        emptyLabel.isHidden = count > 0
    }

    // MARK: Selection sync

    @objc private func tableSelectionChanged() {
        syncGridSelection()
        QuickLookCoordinator.shared.selectionChanged(in: self)
        notifySelectionObservers()
    }

    private func syncGridSelection() {
        guard mode == .grid, !syncing else { return }
        syncing = true
        defer { syncing = false }
        let wanted = Set(selectedIndexes.map { IndexPath(item: $0, section: 0) })
        if collectionView.selectionIndexPaths != wanted {
            collectionView.selectionIndexPaths = wanted
        }
    }

    private func selectRow(_ index: Int?) {
        selectRows(index.map { IndexSet(integer: $0) } ?? IndexSet())
    }

    private func selectRows(_ rows: IndexSet) {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        tableView.selectRowIndexes(rows, byExtendingSelection: false)
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        selectRows(IndexSet(collectionView.selectionIndexPaths.map(\.item)))
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        selectRows(IndexSet(collectionView.selectionIndexPaths.map(\.item)))
    }

    @objc private func tableDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0 else { return }
        delegate?.resultsBrowser(self, activate: row)
    }

    // MARK: Grid data

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        delegate?.resultCount(in: self) ?? 0
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: ResultGridItem.identifier, for: indexPath)
        guard let cell = item as? ResultGridItem, let delegate else { return item }
        let index = indexPath.item
        cell.configure(delegate.resultItem(in: self, at: index))
        cell.onToggle = { [weak self] in
            guard let self else { return }
            self.delegate?.resultsBrowser(self, toggleCheckAt: index)
        }
        return cell
    }

    // MARK: Context menu

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let index: Int
        if menu === tableView.menu { index = tableView.clickedRow }
        else { index = collectionView.clickedIndex ?? -1 }
        guard let delegate, index >= 0, index < delegate.resultCount(in: self) else {
            // Empty space: only the selection commands apply.
            contextIndex = nil
            addSelectionItems(to: menu)
            return
        }
        contextIndex = index
        if !selectedIndexes.contains(index) {
            selectRow(index)
            syncGridSelection()
        }
        let item = delegate.resultItem(in: self, at: index)
        let extras = delegate.extraMenuItems(in: self, at: index)
        if !extras.isEmpty {
            extras.forEach(menu.addItem)
            menu.addItem(.separator())
        }
        let hasURL = item.url != nil
        add(menu, "Reveal in Finder", "folder", #selector(revealClicked), enabled: hasURL)
        add(menu, "Quick Look", "eye", #selector(quickLookClicked), enabled: hasURL)
        add(menu, "Copy Path", "doc.on.doc", #selector(copyPathClicked), enabled: hasURL)
        menu.addItem(.separator())
        add(menu, selectedIndexes.count > 1 ? "Exclude \(selectedIndexes.count) Items from Results" : "Exclude from Results",
            "eye.slash", #selector(excludeClicked), enabled: hasURL)
        menu.addItem(.separator())
        addSelectionItems(to: menu)
        menu.addItem(.separator())
        let trash = add(menu, "Move to Trash…", "trash", #selector(trashClicked), enabled: false)
        switch delegate.trashAvailability(in: self, at: index) {
        case .available: trash.isEnabled = true
        case .unavailable(let reason): trash.toolTip = reason
        }
        if delegate.supportsMultiTrash, selectedIndexes.count > 1 {
            trash.title = "Move \(selectedIndexes.count) Items to Trash…"
            trash.isEnabled = canTrashSelection
        }
    }

    private func addSelectionItems(to menu: NSMenu) {
        let hasRows = (delegate?.resultCount(in: self) ?? 0) > 0
        add(menu, "Select All", "checklist.checked", #selector(selectAllClicked), enabled: hasRows)
        add(menu, "Select None", "checklist.unchecked", #selector(selectNoneClicked), enabled: hasRows)
        add(menu, "Invert Selection", "arrow.left.arrow.right", #selector(invertClicked), enabled: hasRows)
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ symbol: String, _ action: Selector, enabled: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = enabled
        menu.addItem(item)
        return item
    }

    private var contextURL: URL? {
        guard let index = contextIndex, let delegate, index < delegate.resultCount(in: self) else { return nil }
        return delegate.resultItem(in: self, at: index).url
    }

    @objc private func selectAllClicked() { applyBulk(.all) }
    @objc private func selectNoneClicked() { applyBulk(.none) }
    @objc private func invertClicked() { applyBulk(.invert) }

    @objc private func revealClicked() {
        let urls = selectedURLs
        if urls.count > 1 { NSWorkspace.shared.activateFileViewerSelecting(urls) } else { revealSelection(contextURL) }
    }
    @objc private func quickLookClicked() {
        // Open after the context menu has finished tracking, or the panel cannot take key.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.mode == .grid ? self.collectionView : self.tableView)
            QuickLookCoordinator.shared.toggle(from: self)
        }
    }
    @objc private func copyPathClicked() {
        guard let url = contextURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }
    @objc private func excludeClicked() {
        let urls = selectedURLs.count > 1 ? selectedURLs : [contextURL].compactMap { $0 }
        ExclusionStore.shared.add(urls)
    }
    @objc private func trashClicked() {
        if delegate?.supportsMultiTrash == true {
            trashSelection()
            return
        }
        guard let index = contextIndex else { return }
        delegate?.resultsBrowser(self, moveToTrash: index)
    }

    // MARK: Actions used by the main menu

    func revealSelection(_ url: URL? = nil) {
        let urls = url.map { [$0] } ?? selectedURLs
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func excludeSelection() {
        ExclusionStore.shared.add(selectedURLs)
    }

    var canTrashSelection: Bool {
        if let delegate, delegate.supportsMultiTrash {
            let count = delegate.resultCount(in: self)
            return selectedIndexes.contains { index in
                guard index < count, case .available = delegate.trashAvailability(in: self, at: index) else { return false }
                return true
            }
        }
        guard selectedIndexes.count == 1, let index = selectedIndex, let delegate else { return false }
        if case .available = delegate.trashAvailability(in: self, at: index) { return true }
        return false
    }

    func trashSelection() {
        if let delegate, delegate.supportsMultiTrash {
            guard canTrashSelection else { return }
            delegate.resultsBrowser(self, moveToTrash: selectedIndexes)
            return
        }
        guard let index = selectedIndex, canTrashSelection else { return }
        delegate?.resultsBrowser(self, moveToTrash: index)
    }
}

/// Space toggles Quick Look, like Finder. Select All goes to the page so checkbox pages check items.
final class ResultsTableView: NSTableView {
    override func selectAll(_ sender: Any?) {
        if let browser = enclosingBrowser { browser.applyBulk(.all) } else { super.selectAll(sender) }
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ", let browser = enclosingBrowser {
            QuickLookCoordinator.shared.toggle(from: browser)
        } else if event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0, let browser = enclosingBrowser {
            browser.delegate?.resultsBrowser(browser, activate: selectedRow)
        } else {
            super.keyDown(with: event)
        }
    }

    fileprivate var enclosingBrowser: ResultsBrowser? {
        var view = superview
        while let current = view, !(current is ResultsBrowser) { view = current.superview }
        return view as? ResultsBrowser
    }
}

final class ResultsCollectionView: NSCollectionView {
    fileprivate(set) var clickedIndex: Int?
    var onActivate: ((Int) -> Void)?

    override func selectAll(_ sender: Any?) {
        if let browser = enclosingBrowser { browser.applyBulk(.all) } else { super.selectAll(sender) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        clickedIndex = indexPathForItem(at: point)?.item
        return super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2, let index = selectionIndexPaths.first?.item { onActivate?(index) }
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ", let browser = enclosingBrowser {
            QuickLookCoordinator.shared.toggle(from: browser)
        } else if event.keyCode == 36 || event.keyCode == 76, let index = selectionIndexPaths.first?.item {
            onActivate?(index)
        } else {
            super.keyDown(with: event)
        }
    }

    private var enclosingBrowser: ResultsBrowser? {
        var view = superview
        while let current = view, !(current is ResultsBrowser) { view = current.superview }
        return view as? ResultsBrowser
    }
}

/// One reusable grid tile: icon, name, size, location, and an optional selection checkbox.
final class ResultGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("ResultGridItem")
    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    var onToggle: (() -> Void)?

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.cornerRadius = 12
        root.layer?.cornerCurve = .continuous
        root.layer?.borderWidth = 1
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.symbolConfiguration = .init(pointSize: 34, weight: .regular)
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        sizeLabel.alignment = .center
        pathLabel.font = .systemFont(ofSize: 10.5)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.alignment = .center
        pathLabel.lineBreakMode = .byTruncatingMiddle
        badgeLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byTruncatingTail
        checkbox.target = self
        checkbox.action = #selector(toggled)

        let stack = NSStackView(views: [icon, titleLabel, sizeLabel, pathLabel, badgeLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 3
        stack.setCustomSpacing(8, after: icon)
        stack.translatesAutoresizingMaskIntoConstraints = false
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        root.addSubview(checkbox)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 48), icon.heightAnchor.constraint(equalToConstant: 48),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pathLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            badgeLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            checkbox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            checkbox.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
        ])
        view = root
        updateAppearance()
    }

    func configure(_ item: ResultItem) {
        titleLabel.stringValue = item.title
        sizeLabel.stringValue = item.detail
        pathLabel.stringValue = item.subtitle
        view.toolTip = item.url?.path ?? item.subtitle
        badgeLabel.stringValue = item.badge ?? ""
        badgeLabel.isHidden = item.badge == nil
        badgeLabel.textColor = item.badgeIsError ? .systemRed : .secondaryLabelColor
        checkbox.isHidden = item.isChecked == nil
        checkbox.state = item.isChecked == true ? .on : .off
        checkbox.isEnabled = item.checkEnabled
        checkbox.setAccessibilityLabel("Select \(item.title)")
        icon.image = Self.image(for: item)
    }

    private static func image(for item: ResultItem) -> NSImage? {
        if let symbol = item.symbol { return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        guard let path = item.url?.path else { return NSImage(systemSymbolName: "doc", accessibilityDescription: nil) }
        if let cached = icons.object(forKey: path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        icons.setObject(image, forKey: path as NSString)
        return image
    }

    @objc private func toggled() { onToggle?() }

    override var isSelected: Bool { didSet { updateAppearance() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { updateAppearance() } }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateAppearance()
    }

    private func updateAppearance() {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let selected = isSelected || highlightState == .forSelection
            view.layer?.backgroundColor = selected
                ? NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
                : NSColor.quaternaryLabelColor.withAlphaComponent(0.08).cgColor
            view.layer?.borderColor = selected
                ? NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
                : NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        }
    }
}

extension NSTableView {
    /// A reused single-label cell for `identifier`.
    func reusableLabelCell(_ identifier: NSUserInterfaceItemIdentifier, owner: Any?, wraps: Bool = false) -> NSTableCellView {
        if let cell = makeView(withIdentifier: identifier, owner: owner) as? NSTableCellView, cell.textField != nil {
            cell.textField?.textColor = .labelColor
            cell.toolTip = nil
            return cell
        }
        let cell = NSTableCellView()
        cell.identifier = identifier
        let label = wraps ? NSTextField(wrappingLabelWithString: "") : NSTextField(labelWithString: "")
        label.maximumNumberOfLines = wraps ? 2 : 1
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return cell
    }
}

/// Persists the person's exclusions and tells pages to refilter.
@MainActor
final class ExclusionStore {
    static let shared = ExclusionStore()
    static let didChange = Notification.Name("MacCleanExclusionsDidChange")
    private let key = "ResultExclusions"
    private(set) var exclusions: ResultExclusions

    private init() {
        exclusions = ResultExclusions(paths: UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    func excludes(_ url: URL) -> Bool { exclusions.excludes(url) }

    func add(_ url: URL) { add([url]) }

    func add(_ urls: [URL]) {
        var changed = false
        for url in urls where exclusions.add(url) { changed = true }
        guard changed else { NSSound.beep(); return }
        save()
    }

    func remove(_ path: String) {
        exclusions.remove(path)
        save()
    }

    private func save() {
        UserDefaults.standard.set(exclusions.paths, forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// Quick Look for the selected result. The main window controller hands the panel to this
/// object when it takes control of it.
@MainActor
final class QuickLookCoordinator: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    static let shared = QuickLookCoordinator()
    private weak var browser: ResultsBrowser?
    private var url: URL?

    func toggle(from browser: ResultsBrowser) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        self.browser = browser
        url = browser.selectedURL
        guard url != nil else { NSSound.beep(); return }
        panel.makeKeyAndOrderFront(nil)
    }

    func selectionChanged(in browser: ResultsBrowser) {
        guard browser === self.browser, QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        url = browser.selectedURL
        panel.reloadData()
    }

    func attach(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    func detach(_ panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        url as NSURL?
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, let browser else { return false }
        // Arrow keys move the selection in the results while the panel is open.
        let view: NSView = browser.mode == .grid ? browser.collectionView : browser.tableView
        view.keyDown(with: event)
        return true
    }
}
