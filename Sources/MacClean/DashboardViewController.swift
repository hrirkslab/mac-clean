import AppKit
import Foundation
import MacCleanCore

/// Overview and Repositories pages. One scan fills both.
@MainActor
final class DashboardViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate, ResultsBrowserDelegate {
    enum Section: Int { case storage, repositories }
    private let navigate: (AppSection) -> Void
    private let openFolder: (URL?) -> Void
    private let openButton = NSButton(title: "Inspect Full Folder", target: nil, action: nil)
    private let capacityLabel = NSTextField(labelWithString: "")
    private let usageBar = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "Review disk capacity, then scan when ready.")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let titleStack = SectionStyle.header("Overview", subtitle: "")
    private let resultsBrowser = ResultsBrowser()
    private var tableView: NSTableView { resultsBrowser.tableView }
    private var items: [DashboardItem] = []
    private var repositories: [(remote: String, location: URL)] = []
    private var visibleItems: [DashboardItem] = []
    private var visibleRepositories: [(remote: String, location: URL)] = []
    private var search = ""
    private var section: Section = .storage
    private var scanTask: Task<Void, Never>?
    private let analysis = AnalysisNote()
    private var report: DashboardReport?
    private lazy var trashButton = TrashFlow.button(target: self, action: #selector(trashSelected))
    /// True while the rows come from a saved snapshot that this session has not rescanned.
    private var showsSavedResults = false
    /// The trash message to keep in the status line while and after the automatic refresh.
    private var pendingOutcome: String?
    /// Set when another page moved items to the Trash after this page's numbers were computed.
    private var numbersMayBeStale = false

    var browser: ResultsBrowser? { resultsBrowser }
    var scanTitle: String { analysis.savedAt == nil ? "Scan Mac" : "Refresh" }
    var canScan: Bool { scanTask == nil }
    var canCancel: Bool { scanTask != nil && scanTask?.isCancelled == false }
    var sortKeys: [(SortKey, String)] {
        section == .storage ? [(.size, "Size"), (.name, "Name")] : [(.name, "Path"), (.kind, "Origin")]
    }
    private var storageSort = SortOrder(key: .size, ascending: false)
    private var repositorySort = SortOrder(key: .kind, ascending: true)
    var sortOrder: SortOrder? { section == .storage ? storageSort : repositorySort }

    func applySort(_ order: SortOrder) {
        if section == .storage { storageSort = order } else { repositorySort = order }
        refilter()
    }

    init(navigate: @escaping (AppSection) -> Void, openFolder: @escaping (URL?) -> Void) {
        self.navigate = navigate
        self.openFolder = openFolder
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refilter), name: ExclusionStore.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(itemsMovedElsewhere(_:)), name: TrashFlow.didMoveItems, object: nil)
    }

    @objc private func itemsMovedElsewhere(_ note: Notification) {
        guard note.object as AnyObject? !== self, report != nil else { return }
        numbersMayBeStale = true
        if scanTask == nil { updateScopeDescription() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = NSView()
        buildInterface()
        if let capacity = StorageDashboard.capacity() { showCapacity(capacity) }
        else {
            capacityLabel.stringValue = "Startup volume capacity is unavailable."
            usageBar.doubleValue = 0
        }
        show(section)
        restoreSavedResults()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        analysis.refresh()
    }

    private func buildInterface() {
        capacityLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        capacityLabel.textColor = .labelColor
        usageBar.isIndeterminate = false
        usageBar.minValue = 0
        usageBar.maxValue = 1
        usageBar.controlSize = .regular
        usageBar.style = .bar
        SectionStyle.status(statusLabel)
        SectionStyle.secondary(detailLabel)
        detailLabel.maximumNumberOfLines = 2

        let diskIcon = NSImageView(image: NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil) ?? NSImage())
        diskIcon.symbolConfiguration = .init(pointSize: 26, weight: .regular)
        diskIcon.contentTintColor = .controlAccentColor
        let capacityText = NSStackView(views: [capacityLabel, usageBar])
        capacityText.orientation = .vertical
        capacityText.alignment = .leading
        capacityText.spacing = 8
        let capacityRow = NSStackView(views: [diskIcon, capacityText])
        capacityRow.orientation = .horizontal
        capacityRow.alignment = .centerY
        capacityRow.spacing = 14
        let capacityCard = Glass.panel(capacityRow)

        openButton.bezelStyle = .push
        openButton.target = self
        openButton.action = #selector(openSelection)
        openButton.isEnabled = false
        let cleanupButton = SectionStyle.button("Review Junk Caches", symbol: "sparkles", target: self, action: #selector(reviewCleanup))
        let advisorButton = SectionStyle.button("Storage Advisor", symbol: "lightbulb", target: self, action: #selector(showAdvisor))
        let actions = NSStackView(views: [cleanupButton, advisorButton, NSView(), SelectionSummaryLabel(browser: resultsBrowser), trashButton, openButton])
        actions.orientation = .horizontal
        actions.spacing = 8

        tableView.rowHeight = 30
        tableView.dataSource = self
        tableView.delegate = self
        tableView.addTableColumn(makeColumn("name", title: "Location", width: 460))
        tableView.addTableColumn(makeColumn("size", title: "Allocated size", width: 200))
        resultsBrowser.delegate = self
        resultsBrowser.emptyMessage = "Choose Scan Mac in the toolbar to rank storage by allocated size."
        let results = Glass.contentSurface(resultsBrowser)

        let footer = NSStackView(views: [statusLabel, analysis.label, detailLabel])
        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 3

        let root = NSStackView(views: [titleStack, capacityCard, actions, results, footer])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            capacityCard.widthAnchor.constraint(equalTo: root.widthAnchor),
            usageBar.widthAnchor.constraint(equalTo: capacityText.widthAnchor),
            capacityText.widthAnchor.constraint(equalTo: capacityRow.widthAnchor, constant: -54),
            actions.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: footer.widthAnchor),
            analysis.label.widthAnchor.constraint(equalTo: footer.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: footer.widthAnchor),
        ])
        results.setContentHuggingPriority(.defaultLow, for: .vertical)
        results.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    private func makeColumn(_ id: String, title: String, width: CGFloat) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        return column
    }

    private func showCapacity(_ capacity: VolumeCapacity) {
        let total = max(Int64(0), capacity.totalBytes)
        let free = min(total, max(Int64(0), capacity.freeBytes))
        let used = total - free
        capacityLabel.stringValue = "\(Self.bytes(used)) used of \(Self.bytes(total)) · \(Self.bytes(free)) available"
        usageBar.doubleValue = total > 0 ? Double(used) / Double(total) : 0
        usageBar.toolTip = "Capacity for the startup volume"
    }

    func performScan() {
        guard scanTask == nil else { return }
        if let capacity = StorageDashboard.capacity() { showCapacity(capacity) }
        // A refresh keeps the saved rows on screen until the new results replace them.
        if analysis.savedAt == nil {
            items = []
            repositories = []
            refilter()
            resultsBrowser.emptyMessage = "Scanning storage and repository locations…"
        }
        statusLabel.stringValue = analysis.savedAt == nil ? "Scanning storage and repository locations…"
            : "Recalculating storage and repository locations…"
        detailLabel.stringValue = ""
        numbersMayBeStale = false
        if let outcome = pendingOutcome { statusLabel.stringValue = TrashFlow.refreshingStatus(outcome) }
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<DashboardReport, Error>
            do { result = .success(try StorageDashboard.scan(isCancelled: { Task.isCancelled })) }
            catch { result = .failure(error) }
            await self?.finishScan(result)
        }
        SectionEvents.post()
    }

    private func finishScan(_ result: Result<DashboardReport, Error>) {
        let cancelled = scanTask?.isCancelled == true
        scanTask = nil
        SectionEvents.post()
        let kept = analysis.savedAt == nil ? "" : " Showing the previous results."
        let outcome = pendingOutcome
        pendingOutcome = nil
        if cancelled {
            show(section)
            statusLabel.stringValue = outcome.map { TrashFlow.finalStatus($0, .cancelled) } ?? "Scan cancelled." + kept
            return
        }
        switch result {
        case .success(let report):
            let savedAt = Date()
            apply(report)
            showsSavedResults = false
            analysis.set(savedAt)
            ScanCache.shared.saveInBackground(report, key: ScanCache.Key.dashboard, savedAt: savedAt)
            if let outcome { statusLabel.stringValue = TrashFlow.finalStatus(outcome, .refreshed) }
            SectionEvents.post()
        case .failure(let error):
            statusLabel.stringValue = outcome.map { TrashFlow.finalStatus($0, .failed) } ?? "Scan failed. \(error.localizedDescription)" + kept
        }
    }

    private func apply(_ report: DashboardReport) {
        self.report = report
        resultsBrowser.emptyMessage = "Nothing matched."
        items = report.items
        repositories = report.repositoryGroups.flatMap { group in
            group.locations.map { (remote: group.remote, location: $0) }
        }
        refilter()
        statusLabel.stringValue = "\(items.count.formatted()) storage categories · \(report.repositoryGroups.count.formatted()) matching Git origins · \(report.skippedCount.formatted()) skipped"
        updateScopeDescription()
    }

    /// Shows what the last scan found, without scanning again. Rows whose paths are gone are dropped.
    private func restoreSavedResults() {
        guard let cached = ScanCache.shared.load(DashboardReport.self, key: ScanCache.Key.dashboard) else { return }
        apply(cached.value.removingMissing())
        statusLabel.stringValue += " · saved results"
        showsSavedResults = true
        analysis.set(cached.savedAt)
        SectionEvents.post()
    }

    func forgetCachedResults() {
        guard showsSavedResults, scanTask == nil else { return }
        showsSavedResults = false
        report = nil
        items = []
        repositories = []
        refilter()
        analysis.set(nil)
        statusLabel.stringValue = "Review disk capacity, then scan when ready."
        show(section)
        SectionEvents.post()
    }

    func performCancel() {
        scanTask?.cancel()
        statusLabel.stringValue = "Cancelling scan…"
        SectionEvents.post()
    }

    func show(_ newSection: Section) {
        section = newSection
        guard isViewLoaded else { return }
        let title = section == .storage ? "Overview" : "Repositories"
        let subtitle = section == .storage
            ? "Startup disk capacity and the largest space consumers on the Data volume."
            : "Independent Git checkouts that share an origin. Each can hold different branches or local changes."
        (titleStack.arrangedSubviews[0] as? NSTextField)?.stringValue = title
        (titleStack.arrangedSubviews[1] as? NSTextField)?.stringValue = subtitle
        tableView.tableColumns[0].title = section == .storage ? "Location" : "Checkout"
        tableView.tableColumns[1].title = section == .storage ? "Allocated size" : "Shared Git origin"
        resultsBrowser.emptyMessage = section == .storage
            ? "Choose Scan Mac in the toolbar to rank storage by allocated size."
            : "Choose Scan Mac in the toolbar to find checkouts that share an origin."
        tableView.deselectAll(nil)
        resultsBrowser.reloadData()
        updateOpenButton()
        if scanTask == nil { updateScopeDescription() }
    }

    func applySearch(_ text: String) {
        search = text
        refilter()
    }

    @objc private func refilter() {
        let exclusions = ExclusionStore.shared
        visibleItems = items.filter { !exclusions.excludes($0.url) && ResultSearch.matches(search, [$0.name, $0.url.path]) }
        visibleRepositories = repositories.filter {
            !exclusions.excludes($0.location) && ResultSearch.matches(search, [$0.location.path, $0.remote])
        }
        let storage = storageSort
        visibleItems.sort { a, b in
            if storage.key == .size, let result = storage.compare(a.allocatedBytes, b.allocatedBytes) { return result }
            return storage.compareNames(a.name, b.name)
        }
        let repo = repositorySort
        visibleRepositories.sort { a, b in
            if repo.key == .kind, a.remote != b.remote { return repo.compareNames(a.remote, b.remote) }
            return repo.compareNames(a.location.path, b.location.path)
        }
        guard isViewLoaded else { return }
        tableView.deselectAll(nil)
        resultsBrowser.reloadData()
        updateOpenButton()
    }

    private func updateScopeDescription() {
        var text = switch section {
        case .storage:
            "Allocated sizes cover accessible files on the Data volume. Shared blocks and snapshots affect disk totals. Inspection opens the full folder."
        case .repositories:
            "Checks dev, video-gen, Documents, Downloads, and Desktop. Checkouts with the same origin can have different branches and local changes."
        }
        if numbersMayBeStale { text += " Items were moved to the Trash from another page, so these numbers have changed. Refresh to update them." }
        detailLabel.stringValue = text
    }

    func numberOfRows(in tableView: NSTableView) -> Int { section == .storage ? visibleItems.count : visibleRepositories.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier else { return nil }
        let cell = tableView.reusableLabelCell(id, owner: self)
        guard let label = cell.textField else { return nil }
        label.font = id.rawValue == "size" ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 13)
        if section == .storage, visibleItems.indices.contains(row) {
            let item = visibleItems[row]
            label.stringValue = id.rawValue == "name" ? item.name : Self.bytes(item.allocatedBytes)
            cell.toolTip = id.rawValue == "name" ? item.url.path : "\(Self.bytes(item.logicalBytes)) logical size"
        } else if section == .repositories, visibleRepositories.indices.contains(row) {
            let repository = visibleRepositories[row]
            label.stringValue = id.rawValue == "name" ? (repository.location.path as NSString).abbreviatingWithTildeInPath : repository.remote
            cell.toolTip = repository.location.path
        } else { return nil }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateOpenButton() }
    private func updateOpenButton() {
        openButton.isEnabled = tableView.selectedRow >= 0
        trashButton.isEnabled = scanTask == nil && resultsBrowser.canTrashSelection
    }

    // MARK: Move to Trash

    var supportsMultiTrash: Bool { true }

    @objc private func trashSelected() { resultsBrowser.trashSelection() }

    func trashAvailability(in browser: ResultsBrowser, at index: Int) -> TrashAvailability {
        guard section == .storage else { return .unavailable("Repository checkouts are not removed from here.") }
        guard scanTask == nil else { return .unavailable("A scan is running.") }
        guard visibleItems.indices.contains(index) else { return .unavailable("Nothing to move.") }
        return TrashFlow.availability(for: visibleItems[index].url)
    }

    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash indexes: IndexSet) {
        guard section == .storage, scanTask == nil else { return }
        let rows = indexes.filter { visibleItems.indices.contains($0) }.map {
            TrashRow(url: visibleItems[$0].url, bytes: visibleItems[$0].allocatedBytes)
        }
        TrashFlow.perform(rows) { [weak self] outcome, message in self?.didTrash(outcome, message) }
    }

    /// Drops what is gone, keeps the snapshot's own time, and saves it so trashed rows do not return.
    private func didTrash(_ outcome: TrashPolicy.Report, _ message: String) {
        if !outcome.trashed.isEmpty, let current = report {
            let trimmed = current.removingMissing()
            apply(trimmed)
            ScanCache.shared.saveInBackground(trimmed, key: ScanCache.Key.dashboard, savedAt: analysis.savedAt ?? Date())
        }
        statusLabel.stringValue = message
        updateOpenButton()
        guard !outcome.trashed.isEmpty else { return }
        TrashFlow.announceMoved(from: self)
        // Rescan so parent sizes, category totals and the saved snapshot match the disk. A running scan is left alone.
        guard scanTask == nil else { return }
        pendingOutcome = message
        performScan()
    }

    // MARK: Results browser

    func resultCount(in browser: ResultsBrowser) -> Int { numberOfRows(in: tableView) }

    func resultItem(in browser: ResultsBrowser, at index: Int) -> ResultItem {
        if section == .storage {
            let item = visibleItems[index]
            return ResultItem(title: item.name, subtitle: (item.url.path as NSString).abbreviatingWithTildeInPath,
                              detail: Self.bytes(item.allocatedBytes), url: item.url, bytes: item.allocatedBytes)
        }
        let repository = visibleRepositories[index]
        return ResultItem(title: repository.location.lastPathComponent,
                          subtitle: (repository.location.path as NSString).abbreviatingWithTildeInPath,
                          detail: repository.remote, url: repository.location, symbol: "arrow.triangle.branch")
    }

    func resultsBrowser(_ browser: ResultsBrowser, activate index: Int) { openSelection() }

    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem] {
        let item = NSMenuItem(title: "Inspect Full Folder", action: #selector(openSelection), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        return [item]
    }

    @objc private func openSelection() {
        let row = tableView.selectedRow
        if section == .storage, visibleItems.indices.contains(row) { openFolder(visibleItems[row].url) }
        else if section == .repositories, visibleRepositories.indices.contains(row) { openFolder(visibleRepositories[row].location) }
    }

    @objc private func reviewCleanup() { navigate(.junk) }
    @objc private func showAdvisor() { navigate(.advisor) }

    private static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}
