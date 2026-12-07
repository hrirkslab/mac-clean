import AppKit
import MacCleanCore
import Quartz

enum AppSection: Int, CaseIterable {
    case overview, repositories, junk, applications, advisor, containers, downloads, folders, exclusions

    var title: String {
        switch self {
        case .overview: "Overview"
        case .repositories: "Repositories"
        case .junk: "Junk Caches"
        case .applications: "Applications"
        case .advisor: "Storage Advisor"
        case .containers: "Containers"
        case .downloads: "Downloads"
        case .folders: "Folder Explorer"
        case .exclusions: "Exclusions"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "internaldrive"
        case .repositories: "arrow.triangle.branch"
        case .junk: "sparkles"
        case .applications: "app.badge"
        case .advisor: "lightbulb"
        case .containers: "shippingbox"
        case .downloads: "arrow.down.circle"
        case .folders: "folder"
        case .exclusions: "eye.slash"
        }
    }

    static let groups: [(String, [AppSection])] = [
        ("Storage", [.overview, .repositories]),
        ("Clean Up", [.junk, .applications, .advisor, .containers]),
        ("Explore", [.downloads, .folders]),
        ("Settings", [.exclusions]),
    ]
}

enum SortKey: Int, CaseIterable {
    case name, size, date, kind

    var title: String {
        switch self {
        case .name: "Name"
        case .size: "Size"
        case .date: "Date"
        case .kind: "Kind"
        }
    }
}

struct SortOrder: Equatable {
    var key: SortKey
    var ascending: Bool

    /// Orders two values with the chosen direction; `nil` dates and sizes always sort last.
    func compare<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool? {
        switch (lhs, rhs) {
        case let (l?, r?) where l != r: return ascending ? l < r : l > r
        case (_?, nil): return true
        case (nil, _?): return false
        default: return nil
        }
    }

    func compareNames(_ lhs: String, _ rhs: String) -> Bool {
        let result = lhs.localizedStandardCompare(rhs)
        return ascending ? result == .orderedAscending : result == .orderedDescending
    }
}

/// A page shown in the main window's content area.
@MainActor
protocol SectionPage: NSViewController {
    var browser: ResultsBrowser? { get }
    var scanTitle: String { get }
    var canScan: Bool { get }
    var canCancel: Bool { get }
    func performScan()
    func performCancel()
    func applySearch(_ text: String)
    /// Sort keys this page offers, with names for each key (for example "Last Used" for `.date`).
    var sortKeys: [(SortKey, String)] { get }
    var sortOrder: SortOrder? { get }
    func applySort(_ order: SortOrder)
    /// Whether Select All / None / Invert apply to the page right now.
    var canBulkSelect: Bool { get }
    func applyBulk(_ operation: BulkSelection)
    /// Clears results that are still the snapshot restored from disk (after "Forget Saved Results").
    func forgetCachedResults()
}

extension SectionPage {
    var browser: ResultsBrowser? { nil }
    var canCancel: Bool { false }
    func performCancel() {}
    func applySearch(_ text: String) {}
    var sortKeys: [(SortKey, String)] { [] }
    var sortOrder: SortOrder? { nil }
    func applySort(_ order: SortOrder) {}
    var canBulkSelect: Bool { browser.map { $0.delegate?.resultCount(in: $0) ?? 0 > 0 } ?? false }
    func applyBulk(_ operation: BulkSelection) { browser?.applyBulk(operation) }
    func forgetCachedResults() {}
}

enum SectionEvents {
    /// Pages post this when a scan or move starts or ends, so the toolbar and menus refresh.
    static let stateDidChange = Notification.Name("MacCleanSectionStateDidChange")

    @MainActor static func post() { NotificationCenter.default.post(name: stateDidChange, object: nil) }
}

/// The single main window: a glass sidebar for navigation, a toolbar for the current page's
/// actions, and the selected page in the content area.
@MainActor
final class MainWindowController: NSWindowController, NSToolbarDelegate, NSMenuItemValidation, NSMenuDelegate {
    private let split = NSSplitViewController()
    private let sidebar = SidebarViewController()
    private let container = ContentContainerViewController()
    private var pages: [AppSection: SectionPage] = [:]
    private lazy var dashboard = DashboardViewController(navigate: { [weak self] in self?.show($0) },
                                                         openFolder: { [weak self] in self?.openFolder($0) })
    private(set) var current: AppSection = .overview
    private var backStack: [AppSection] = []
    private var forwardStack: [AppSection] = []
    private var searchText = ""
    private var viewMode = ResultsViewMode.current

    private weak var scanItem: NSToolbarItem?
    private weak var cancelItem: NSToolbarItem?
    private weak var navigationGroup: NSToolbarItemGroup?
    private weak var viewModeGroup: NSToolbarItemGroup?
    private weak var searchItem: NSSearchToolbarItem?
    private weak var sortItem: NSMenuToolbarItem?
    private weak var selectItem: NSMenuToolbarItem?

    private enum ToolbarID {
        static let navigation = NSToolbarItem.Identifier("navigation")
        static let scan = NSToolbarItem.Identifier("scan")
        static let cancel = NSToolbarItem.Identifier("cancel")
        static let viewMode = NSToolbarItem.Identifier("viewMode")
        static let sort = NSToolbarItem.Identifier("sort")
        static let select = NSToolbarItem.Identifier("select")
        static let search = NSToolbarItem.Identifier("search")
    }

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Mac Clean"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 860, height: 520)
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.setFrameAutosaveName("MacCleanMainWindow")
        super.init(window: window)

        sidebar.onSelect = { [weak self] in self?.show($0) }
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 190
        sidebarItem.maximumThickness = 300
        sidebarItem.canCollapse = true
        let contentItem = NSSplitViewItem(viewController: container)
        contentItem.minimumThickness = 620
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        split.splitView.autosaveName = "MacCleanSidebar"
        window.contentViewController = split
        if window.frame.width < 860 { window.setContentSize(NSSize(width: 1080, height: 700)) }
        window.center()

        let toolbar = NSToolbar(identifier: "MacCleanToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        NotificationCenter.default.addObserver(self, selector: #selector(sectionStateChanged), name: SectionEvents.stateDidChange, object: nil)
        NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).compactMap(\.submenu)
            .first { $0.identifier == MainMenu.sortMenuID }?.delegate = self
        show(.overview, recordHistory: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    // MARK: Navigation

    func show(_ section: AppSection, recordHistory: Bool = true) {
        if recordHistory, section != current {
            backStack.append(current)
            if backStack.count > 50 { backStack.removeFirst() }
            forwardStack.removeAll()
        }
        current = section
        let page = page(for: section)
        if section == .overview || section == .repositories { dashboard.show(section == .repositories ? .repositories : .storage) }
        container.display(page)
        page.browser?.mode = viewMode
        page.applySearch(searchText)
        sidebar.select(section)
        window?.title = section.title
        window?.subtitle = "Mac Clean"
        updateToolbar()
    }

    func openFolder(_ folder: URL?) {
        show(.folders)
        guard let explorer = pages[.folders] as? FolderExplorerViewController else { return }
        if let folder { explorer.startScan(folder) } else { explorer.chooseFolder() }
    }

    private func page(for section: AppSection) -> SectionPage {
        if let page = pages[section] { return page }
        let page: SectionPage
        switch section {
        case .overview, .repositories: page = dashboard
        case .junk: page = CleanupViewController(navigate: { [weak self] in self?.show($0) })
        case .applications: page = ApplicationsViewController()
        case .advisor: page = StorageAdvisorViewController(navigate: { [weak self] in self?.show($0) })
        case .containers: page = ContainerViewController()
        case .downloads: page = FolderExplorerViewController(fixedFolder: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true))
        case .folders: page = FolderExplorerViewController(fixedFolder: nil)
        case .exclusions: page = ExclusionsViewController()
        }
        pages[section] = page
        return page
    }

    private var currentPage: SectionPage? { pages[current] }
    private var currentBrowser: ResultsBrowser? { currentPage?.browser }

    @objc func goBack(_ sender: Any?) {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(current)
        show(previous, recordHistory: false)
    }

    @objc func goForward(_ sender: Any?) {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(current)
        show(next, recordHistory: false)
    }

    @objc func goToSection(_ sender: NSMenuItem) {
        if let section = AppSection(rawValue: sender.tag) { show(section) }
    }

    @objc private func navigationClicked(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { goBack(sender) } else { goForward(sender) }
    }

    // MARK: Page actions

    @objc func scan(_ sender: Any?) { if currentPage?.canScan == true { currentPage?.performScan() } }
    @objc func cancelScan(_ sender: Any?) { if currentPage?.canCancel == true { currentPage?.performCancel() } }
    @objc func chooseFolder(_ sender: Any?) { openFolder(nil) }

    /// Deletes every saved scan result after a confirmation, and clears pages still showing one.
    @objc func forgetSavedResults(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Forget all saved results?"
        alert.informativeText = "Mac Clean keeps what each page last analysed so it can show it again at once. This deletes those saved results and clears any page still showing one. Nothing on your disk is touched; scan again to recalculate."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Forget Saved Results").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        ScanCache.shared.clearAll()
        for page in pages.values { page.forgetCachedResults() }
        updateToolbar()
    }
    @objc func showAsList(_ sender: Any?) { setViewMode(.list) }
    @objc func showAsGrid(_ sender: Any?) { setViewMode(.grid) }
    @objc func revealInFinder(_ sender: Any?) { currentBrowser?.revealSelection() }
    @objc func excludeSelection(_ sender: Any?) { currentBrowser?.excludeSelection() }
    @objc func moveSelectionToTrash(_ sender: Any?) { currentBrowser?.trashSelection() }
    @objc func toggleQuickLook(_ sender: Any?) { if let browser = currentBrowser { QuickLookCoordinator.shared.toggle(from: browser) } }
    // Select All reaches here only when no text field or table is handling it first, so ⌘A in the
    // search field still selects its text. None and Invert have no text meaning, so they never apply while typing.
    @objc override func selectAll(_ sender: Any?) { bulk(.all) }
    @objc func selectNone(_ sender: Any?) { bulk(.none) }
    @objc func invertSelection(_ sender: Any?) { bulk(.invert) }

    private var isEditingText: Bool { window?.firstResponder is NSText }

    private func bulk(_ operation: BulkSelection) {
        guard !isEditingText, let page = currentPage, page.canBulkSelect else { return }
        page.applyBulk(operation)
    }

    @objc func sortBy(_ sender: NSMenuItem) {
        guard let page = currentPage, let key = SortKey(rawValue: sender.tag) else { return }
        let current = page.sortOrder
        // Choosing the active key again flips the direction; a new key starts in its natural direction.
        let ascending = current?.key == key ? !(current?.ascending ?? true) : (key == .name || key == .kind)
        page.applySort(SortOrder(key: key, ascending: ascending))
        updateToolbar()
    }

    @objc func sortAscending(_ sender: Any?) { setDirection(true) }
    @objc func sortDescending(_ sender: Any?) { setDirection(false) }

    private func setDirection(_ ascending: Bool) {
        guard let page = currentPage, var order = page.sortOrder else { return }
        order.ascending = ascending
        page.applySort(order)
        updateToolbar()
    }

    /// The sort menu for the current page, shared by the toolbar and the View menu.
    private func makeSortMenu() -> NSMenu {
        let menu = NSMenu(title: "Sort By")
        guard let page = currentPage, !page.sortKeys.isEmpty else { return menu }
        for (key, title) in page.sortKeys {
            let item = NSMenuItem(title: title, action: #selector(sortBy(_:)), keyEquivalent: "")
            item.tag = key.rawValue
            item.target = self
            item.state = page.sortOrder?.key == key ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let ascending = NSMenuItem(title: "Ascending", action: #selector(sortAscending(_:)), keyEquivalent: "")
        ascending.target = self
        ascending.state = page.sortOrder?.ascending == true ? .on : .off
        let descending = NSMenuItem(title: "Descending", action: #selector(sortDescending(_:)), keyEquivalent: "")
        descending.target = self
        descending.state = page.sortOrder?.ascending == false ? .on : .off
        menu.addItem(ascending)
        menu.addItem(descending)
        return menu
    }

    private func makeSelectMenu() -> NSMenu {
        let menu = NSMenu(title: "Select")
        for (title, symbolName, action) in [("Select All", "checklist.checked", #selector(selectAll(_:))),
                                             ("Select None", "checklist.unchecked", #selector(selectNone(_:))),
                                             ("Invert Selection", "arrow.left.arrow.right", #selector(invertSelection(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.image = symbol(symbolName, title)
            menu.addItem(item)
        }
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let fresh = makeSortMenu()
        menu.removeAllItems()
        fresh.items.forEach { item in fresh.removeItem(item); menu.addItem(item) }
    }

    @objc func focusSearch(_ sender: Any?) {
        guard let searchItem else { return }
        searchItem.beginSearchInteraction()
    }

    @objc private func viewModeClicked(_ sender: NSToolbarItemGroup) {
        setViewMode(sender.selectedIndex == 1 ? .grid : .list)
    }

    private func setViewMode(_ mode: ResultsViewMode) {
        viewMode = mode
        ResultsViewMode.current = mode
        for page in pages.values { page.browser?.mode = mode }
        updateToolbar()
    }

    @objc private func searchChanged(_ field: NSSearchField) {
        searchText = field.stringValue
        currentPage?.applySearch(searchText)
    }

    @objc private func sectionStateChanged() { updateToolbar() }

    private func updateToolbar() {
        let page = currentPage
        scanItem?.isEnabled = page?.canScan == true
        scanItem?.label = page?.scanTitle ?? "Scan"
        scanItem?.toolTip = page?.scanTitle
        cancelItem?.isEnabled = page?.canCancel == true
        if let group = navigationGroup, group.subitems.count == 2 {
            group.subitems[0].isEnabled = !backStack.isEmpty
            group.subitems[1].isEnabled = !forwardStack.isEmpty
        }
        if let group = viewModeGroup {
            group.isEnabled = page?.browser != nil
            group.subitems.forEach { $0.isEnabled = page?.browser != nil }
            group.selectedIndex = viewMode == .grid ? 1 : 0
        }
        selectItem?.isEnabled = page?.browser != nil
        searchItem?.isEnabled = page?.browser != nil || current == .exclusions
        if let sortItem {
            sortItem.isEnabled = !(page?.sortKeys.isEmpty ?? true)
            sortItem.menu = makeSortMenu()
            if let order = page?.sortOrder, let title = page?.sortKeys.first(where: { $0.0 == order.key })?.1 {
                sortItem.toolTip = "Sorted by \(title), \(order.ascending ? "ascending" : "descending")"
            } else {
                sortItem.toolTip = "Sort results"
            }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(scan(_:)):
            menuItem.title = currentPage?.scanTitle ?? "Scan"
            return currentPage?.canScan == true
        case #selector(cancelScan(_:)): return currentPage?.canCancel == true
        case #selector(goBack(_:)): return !backStack.isEmpty
        case #selector(goForward(_:)): return !forwardStack.isEmpty
        case #selector(goToSection(_:)):
            menuItem.state = menuItem.tag == current.rawValue ? .on : .off
            return true
        case #selector(showAsList(_:)):
            menuItem.state = viewMode == .list ? .on : .off
            return currentBrowser != nil
        case #selector(showAsGrid(_:)):
            menuItem.state = viewMode == .grid ? .on : .off
            return currentBrowser != nil
        case #selector(revealInFinder(_:)), #selector(excludeSelection(_:)), #selector(toggleQuickLook(_:)):
            return currentBrowser?.selectedURL != nil
        case #selector(moveSelectionToTrash(_:)): return currentBrowser?.canTrashSelection == true
        case #selector(focusSearch(_:)): return searchItem?.isEnabled == true
        case #selector(selectAll(_:)), #selector(selectNone(_:)), #selector(invertSelection(_:)):
            return !isEditingText && currentPage?.canBulkSelect == true
        case #selector(sortAscending(_:)), #selector(sortDescending(_:)):
            return currentPage?.sortOrder != nil
        default: return true
        }
    }

    // MARK: Quick Look

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    // Quick Look calls these on the main thread; AppKit does not annotate them.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { QuickLookCoordinator.shared.attach(panel) }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { QuickLookCoordinator.shared.detach(panel) }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, ToolbarID.navigation, .flexibleSpace,
         ToolbarID.scan, ToolbarID.cancel, ToolbarID.viewMode, ToolbarID.select, ToolbarID.sort, ToolbarID.search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case ToolbarID.navigation:
            let group = NSToolbarItemGroup(itemIdentifier: identifier,
                                           images: [symbol("chevron.left", "Back"), symbol("chevron.right", "Forward")],
                                           selectionMode: .momentary, labels: ["Back", "Forward"],
                                           target: self, action: #selector(navigationClicked(_:)))
            group.label = "Navigate"
            group.autovalidates = false
            navigationGroup = group
            return group
        case ToolbarID.scan:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = symbol("arrow.clockwise", "Scan")
            item.label = "Scan"
            item.target = self
            item.action = #selector(scan(_:))
            item.autovalidates = false
            item.isBordered = true
            scanItem = item
            return item
        case ToolbarID.cancel:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = symbol("stop.circle", "Cancel")
            item.label = "Cancel"
            item.toolTip = "Cancel the running scan"
            item.target = self
            item.action = #selector(cancelScan(_:))
            item.autovalidates = false
            item.isBordered = true
            cancelItem = item
            return item
        case ToolbarID.viewMode:
            let group = NSToolbarItemGroup(itemIdentifier: identifier,
                                           images: [symbol("list.bullet", "List"), symbol("square.grid.2x2", "Grid")],
                                           selectionMode: .selectOne, labels: ["List", "Grid"],
                                           target: self, action: #selector(viewModeClicked(_:)))
            group.label = "View"
            group.toolTip = "Show results as a list or a grid"
            group.autovalidates = false
            viewModeGroup = group
            return group
        case ToolbarID.sort:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.image = symbol("arrow.up.arrow.down", "Sort")
            item.label = "Sort"
            item.showsIndicator = true
            item.autovalidates = false
            item.menu = makeSortMenu()
            sortItem = item
            return item
        case ToolbarID.select:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.image = symbol("checklist", "Select")
            item.label = "Select"
            item.toolTip = "Select All, Select None or Invert Selection"
            item.showsIndicator = true
            item.autovalidates = false
            item.menu = makeSelectMenu()
            selectItem = item
            return item
        case ToolbarID.search:
            let item = NSSearchToolbarItem(itemIdentifier: identifier)
            item.searchField.placeholderString = "Filter results"
            item.searchField.target = self
            item.searchField.action = #selector(searchChanged(_:))
            item.searchField.sendsSearchStringImmediately = true
            searchItem = item
            return item
        default:
            return nil
        }
    }

    private func symbol(_ name: String, _ description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
    }
}

/// Hosts the selected page over the glass backdrop.
@MainActor
final class ContentContainerViewController: NSViewController {
    private weak var currentPage: NSViewController?

    override func loadView() {
        view = GlassBackdropView()
    }

    func display(_ page: NSViewController) {
        guard page !== currentPage else { return }
        if let currentPage {
            currentPage.view.removeFromSuperview()
            currentPage.removeFromParent()
        }
        addChild(page)
        let pageView = page.view
        pageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pageView)
        NSLayoutConstraint.activate([
            pageView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            pageView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            pageView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            pageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        currentPage = page
        page.view.window?.recalculateKeyViewLoop()
    }
}

/// The source list in the sidebar.
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelect: ((AppSection) -> Void)?
    private let outline = NSOutlineView()
    private var programmatic = false
    private var pending: AppSection = .overview

    private final class Group: NSObject {
        let title: String
        let sections: [AppSection]
        init(_ title: String, _ sections: [AppSection]) { self.title = title; self.sections = sections }
    }

    private final class Entry: NSObject {
        let section: AppSection
        init(_ section: AppSection) { self.section = section }
    }

    private let groups = AppSection.groups.map { Group($0.0, $0.1) }
    private lazy var entries: [AppSection: Entry] = Dictionary(uniqueKeysWithValues: AppSection.allCases.map { ($0, Entry($0)) })

    override func loadView() {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.backgroundColor = .clear
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .default
        outline.indentationPerLevel = 0
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Sections")
        scroll.documentView = outline
        view = scroll
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        programmatic = true
        outline.reloadData()
        groups.forEach { outline.expandItem($0) }
        programmatic = false
        select(pending)
    }

    func select(_ section: AppSection) {
        pending = section
        guard isViewLoaded, let entry = entries[section] else { return }
        let row = outline.row(forItem: entry)
        guard row >= 0, outline.selectedRow != row else { return }
        programmatic = true
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        programmatic = false
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let group = item as? Group { return group.sections.count }
        return item == nil ? groups.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let group = item as? Group { return entries[group.sections[index]]! }
        return groups[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is Group }
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is Group }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is Entry }
    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { false }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let group = item as? Group {
            let id = NSUserInterfaceItemIdentifier("HeaderCell")
            let cell = outlineView.reusableLabelCell(id, owner: self)
            cell.textField?.stringValue = group.title
            cell.textField?.font = .systemFont(ofSize: 11, weight: .semibold)
            cell.textField?.textColor = .secondaryLabelColor
            return cell
        }
        guard let entry = item as? Entry else { return nil }
        let id = NSUserInterfaceItemIdentifier("DataCell")
        let cell: NSTableCellView
        if let existing = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            cell = existing
        } else {
            cell = NSTableCellView()
            cell.identifier = id
            let image = NSImageView()
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            image.translatesAutoresizingMaskIntoConstraints = false
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.addSubview(label)
            cell.imageView = image
            cell.textField = label
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 7),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        cell.textField?.stringValue = entry.section.title
        cell.imageView?.image = NSImage(systemSymbolName: entry.section.symbol, accessibilityDescription: nil)
        cell.imageView?.contentTintColor = .controlAccentColor
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !programmatic, let entry = outline.item(atRow: outline.selectedRow) as? Entry else { return }
        onSelect?(entry.section)
    }
}
