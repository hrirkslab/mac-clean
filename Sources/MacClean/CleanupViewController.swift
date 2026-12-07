import AppKit
import Foundation
import MacCleanCore

/// Junk Caches page. Rows map to `candidates` through `visibleRows`; selection, outcomes and
/// moves stay keyed by candidate index so filtering never changes what gets moved.
@MainActor
final class CleanupViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate, ResultsBrowserDelegate {
    private let containersButton = NSButton(title: "Container Storage", target: nil, action: nil)
    private let trashButton = NSButton(title: "Move Selected to Trash…", target: nil, action: nil)
    private let navigate: (AppSection) -> Void
    private let resultsBrowser = ResultsBrowser()
    private var tableView: NSTableView { resultsBrowser.tableView }
    private let statusLabel = NSTextField(labelWithString: "Review caches before removing anything.")
    private let estimateLabel = NSTextField(labelWithString: "Selected estimate: 0 bytes")
    private var candidates: [CacheCandidate] = []
    private var visibleRows: [Int] = []
    private var search = ""
    private var selected = Set<Int>()
    private var outcomes: [Int: String] = [:]
    private var moved = Set<Int>()
    private var scanTask: Task<Void, Never>?
    private var moveTask: Task<Void, Never>?
    private let analysis = AnalysisNote()
    private var showsSavedResults = false
    /// The move message to keep in the status line while and after the automatic refresh.
    private var pendingOutcome: String?

    var browser: ResultsBrowser? { resultsBrowser }
    var scanTitle: String { analysis.savedAt == nil ? "Rescan Caches" : "Refresh Caches" }
    var canScan: Bool { scanTask == nil && moveTask == nil }
    var sortKeys: [(SortKey, String)] { [(.size, "Size"), (.name, "Name"), (.kind, "Cache Type")] }
    private(set) var sortOrder: SortOrder? = SortOrder(key: .size, ascending: false)

    func applySort(_ order: SortOrder) {
        sortOrder = order
        refilter()
    }

    init(navigate: @escaping (AppSection) -> Void) {
        self.navigate = navigate
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(exclusionsChanged), name: ExclusionStore.didChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = NSView()
        buildInterface()
        // A saved snapshot is shown as it is; only a page with nothing saved scans on its own.
        if !restoreSavedResults() { performScan() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        analysis.refresh()
    }

    private func buildInterface() {
        let header = SectionStyle.header("Junk caches", subtitle: "Caches may need to be rebuilt or downloaded again. Browser logins and sessions are outside the cleanup scope.")
        containersButton.bezelStyle = .push
        containersButton.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: nil)
        containersButton.imagePosition = .imageLeading
        containersButton.target = self
        containersButton.action = #selector(showContainers)
        trashButton.bezelStyle = .push
        trashButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        trashButton.imagePosition = .imageLeading
        trashButton.hasDestructiveAction = true
        trashButton.target = self
        trashButton.action = #selector(confirmMoveToTrash)
        trashButton.isEnabled = false
        SectionStyle.status(statusLabel)
        estimateLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        estimateLabel.textColor = .secondaryLabelColor

        tableView.rowHeight = 44
        tableView.dataSource = self
        tableView.delegate = self
        addColumn("check", title: "", width: 28)
        addColumn("item", title: "Item and path", width: 300)
        addColumn("size", title: "Allocated", width: 90)
        addColumn("detail", title: "Impact / result", width: 220)
        resultsBrowser.delegate = self
        resultsBrowser.emptyMessage = "Scanning application caches…"
        let results = Glass.contentSurface(resultsBrowser)

        let selectAll = SectionStyle.button("All", symbol: "checklist.checked", target: self, action: #selector(checkAllShown))
        selectAll.toolTip = "Select every cache shown (⌘A)"
        let selectNone = SectionStyle.button("None", symbol: "checklist.unchecked", target: self, action: #selector(checkNone))
        selectNone.toolTip = "Clear the selection (⇧⌘A)"
        let actionBar = NSStackView(views: [containersButton, selectAll, selectNone, NSView(), estimateLabel, trashButton])
        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 10
        let actionPanel = Glass.panel(actionBar, cornerRadius: 14, padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        let note = NSTextField(wrappingLabelWithString: "Moving items to Trash does not free disk space until you empty Trash.")
        SectionStyle.secondary(note)
        let root = NSStackView(views: [header, actionPanel, results, statusLabel, analysis.label, note])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            actionPanel.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            statusLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            analysis.label.widthAnchor.constraint(equalTo: root.widthAnchor),
            note.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        results.setContentHuggingPriority(.defaultLow, for: .vertical)
        results.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    private func addColumn(_ id: String, title: String, width: CGFloat) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        if id == "check" { column.minWidth = 24; column.maxWidth = 32 }
        tableView.addTableColumn(column)
    }

    func performScan() {
        guard scanTask == nil, moveTask == nil else { return }
        trashButton.isEnabled = false
        // Checks and outcomes belong to the old rows. A refresh keeps those rows on screen, unchecked,
        // until the new results replace them.
        selected.removeAll()
        outcomes.removeAll()
        moved.removeAll()
        if analysis.savedAt == nil {
            candidates = []
            resultsBrowser.emptyMessage = "Scanning application caches…"
        }
        refilter()
        updateEstimate()
        statusLabel.stringValue = analysis.savedAt == nil ? "Scanning application caches…" : "Recalculating application caches…"
        if let outcome = pendingOutcome { statusLabel.stringValue = TrashFlow.refreshingStatus(outcome) }
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<[CacheCandidate], Error>
            do { result = .success(try CacheCleanup.scan(isCancelled: { Task.isCancelled })) }
            catch { result = .failure(error) }
            await self?.finishScan(result)
        }
        SectionEvents.post()
    }

    private func finishScan(_ result: Result<[CacheCandidate], Error>) {
        scanTask = nil
        let outcome = pendingOutcome
        pendingOutcome = nil
        switch result {
        case .success(let found):
            let savedAt = Date()
            candidates = found
            statusLabel.stringValue = "Found \(found.count) cache candidates. Select only items you want to move to Trash."
            showsSavedResults = false
            analysis.set(savedAt)
            ScanCache.shared.saveInBackground(found.map(CachedCacheEntry.init), key: ScanCache.Key.caches, savedAt: savedAt)
            if let outcome { statusLabel.stringValue = TrashFlow.finalStatus(outcome, .refreshed) }
        case .failure(let error):
            statusLabel.stringValue = outcome.map { TrashFlow.finalStatus($0, .failed) }
                ?? "Scan failed: \(error.localizedDescription)" + (analysis.savedAt == nil ? "" : " Showing the previous results.")
        }
        resultsBrowser.emptyMessage = "No cache candidates found."
        refilter()
        updateEstimate()
        SectionEvents.post()
    }

    /// Shows the last scan without scanning again. Each row is checked against the live cache
    /// scopes (`CacheCleanup.restore`), so a row whose folder is gone or no longer qualifies is
    /// dropped, and nothing is checked.
    @discardableResult
    private func restoreSavedResults() -> Bool {
        guard let cached = ScanCache.shared.load([CachedCacheEntry].self, key: ScanCache.Key.caches) else { return false }
        candidates = CacheCleanup.restore(cached.value.filter { FileManager.default.fileExists(atPath: $0.url.path) })
        resultsBrowser.emptyMessage = "No cache candidates found."
        statusLabel.stringValue = "Showing \(candidates.count) saved cache candidates. Select only items you want to move to Trash."
        showsSavedResults = true
        analysis.set(cached.savedAt)
        refilter()
        updateEstimate()
        SectionEvents.post()
        return true
    }

    func forgetCachedResults() {
        guard showsSavedResults, scanTask == nil, moveTask == nil else { return }
        showsSavedResults = false
        candidates = []
        selected.removeAll()
        outcomes.removeAll()
        moved.removeAll()
        analysis.set(nil)
        resultsBrowser.emptyMessage = "Choose Rescan Caches in the toolbar."
        statusLabel.stringValue = "Review caches before removing anything."
        refilter()
        updateEstimate()
        SectionEvents.post()
    }

    func applySearch(_ text: String) {
        search = text
        refilter()
    }

    @objc private func exclusionsChanged() {
        // Hidden candidates cannot stay selected for a move.
        let hidden = selected.filter { candidates.indices.contains($0) && ExclusionStore.shared.excludes(candidates[$0].url) }
        selected.subtract(hidden)
        refilter()
        updateEstimate()
    }

    private func refilter() {
        let exclusions = ExclusionStore.shared
        visibleRows = candidates.indices.filter { index in
            let item = candidates[index]
            return !exclusions.excludes(item.url) && ResultSearch.matches(search, [item.title, item.url.path, item.detail])
        }
        if let order = sortOrder {
            visibleRows.sort { l, r in
                let a = candidates[l], b = candidates[r]
                switch order.key {
                case .size: if let result = order.compare(a.allocatedBytes, b.allocatedBytes) { return result }
                case .kind: if a.title != b.title { return order.compareNames(a.title, b.title) }
                default: break
                }
                return order.compareNames(a.url.path, b.url.path)
            }
        }
        guard isViewLoaded else { return }
        resultsBrowser.reloadData()
    }

    private var hiddenSelectionCount: Int { selected.subtracting(visibleRows).count }

    @objc private func confirmMoveToTrash() {
        let indexes = selected.filter { candidates.indices.contains($0) }.sorted()
        guard !indexes.isEmpty, moveTask == nil, scanTask == nil else { return }
        let bytes = estimate(for: indexes)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move selected caches to Trash?"
        var info = "\(indexes.count.formatted()) selected · \(Self.bytes(bytes)) estimated. Close apps whose caches are selected before continuing."
        if hiddenSelectionCount > 0 {
            info += "\n\n\(hiddenSelectionCount.formatted()) selected item(s) are hidden by the current filter."
        }
        alert.informativeText = info
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        beginMove(indexes)
    }

    private func beginMove(_ indexes: [Int]) {
        trashButton.isEnabled = false
        statusLabel.stringValue = "Moving selected items to Trash…"
        let work = indexes.compactMap { index in candidates.indices.contains(index) ? (index, candidates[index]) : nil }
        moveTask = Task.detached(priority: .userInitiated) { [weak self] in
            var results: [(Int, Result<Void, Error>)] = []
            for (index, candidate) in work {
                do { try CacheCleanup.moveToTrash(candidate); results.append((index, .success(()))) }
                catch { results.append((index, .failure(error))) }
            }
            await self?.finishMove(results)
        }
        resultsBrowser.reloadData()
        SectionEvents.post()
    }

    private func finishMove(_ results: [(Int, Result<Void, Error>)]) {
        moveTask = nil
        for (index, result) in results {
            switch result {
            case .success:
                outcomes[index] = "Moved to Trash"
                selected.remove(index)
                moved.insert(index)
            case .failure(let error): outcomes[index] = "Failed: \(error.localizedDescription)"
            }
        }
        let succeeded = results.filter { if case .success = $0.1 { return true }; return false }.count
        let bytesMoved = results.compactMap { index, result -> Int64? in
            if case .success = result, candidates.indices.contains(index) { return candidates[index].allocatedBytes }
            return nil
        }.reduce(Int64(0), &+)
        var message = "Moved \(succeeded.formatted()) item\(succeeded == 1 ? "" : "s") (\(Self.bytes(bytesMoved))) to the Trash"
        if results.count > succeeded { message += " · \((results.count - succeeded).formatted()) failed" }
        message += "."
        if succeeded > 0 {
            // Drop the moved rows at once, clear every check and outcome, then rescan so the list matches the disk.
            candidates = candidates.enumerated().filter { !moved.contains($0.offset) }.map(\.element)
            selected.removeAll()
            outcomes.removeAll()
            moved.removeAll()
            ScanCache.shared.saveInBackground(candidates.map(CachedCacheEntry.init), key: ScanCache.Key.caches, savedAt: analysis.savedAt ?? Date())
        }
        refilter()
        updateEstimate()
        statusLabel.stringValue = message
        if succeeded > 0 {
            TrashFlow.announceMoved(from: self)
            pendingOutcome = message
            performScan()
        } else {
            SectionEvents.post()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleRows.indices.contains(row), let id = tableColumn?.identifier else { return nil }
        let index = visibleRows[row]
        let item = candidates[index]
        if id.rawValue == "check" {
            let checkbox = (tableView.makeView(withIdentifier: id, owner: self) as? NSButton)
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleSelection(_:)))
            checkbox.identifier = id
            checkbox.tag = index
            checkbox.state = selected.contains(index) ? .on : .off
            checkbox.isEnabled = moveTask == nil && scanTask == nil && !moved.contains(index)
            checkbox.setAccessibilityLabel("Select \(item.title), \(item.url.lastPathComponent)")
            return checkbox
        }
        let cell = tableView.reusableLabelCell(id, owner: self, wraps: id.rawValue != "size")
        guard let label = cell.textField else { return nil }
        label.lineBreakMode = id.rawValue == "item" ? .byTruncatingMiddle : .byTruncatingTail
        label.font = id.rawValue == "size" ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 12.5)
        switch id.rawValue {
        case "item":
            label.stringValue = "\(item.title)\n\((item.url.path as NSString).abbreviatingWithTildeInPath)"
            cell.toolTip = item.url.path
        case "size": label.stringValue = Self.bytes(item.allocatedBytes)
        case "detail":
            label.stringValue = outcomes[index] ?? item.detail
            cell.toolTip = label.stringValue
        default: break
        }
        if outcomes[index]?.hasPrefix("Failed:") == true { label.textColor = .systemRed }
        else if outcomes[index] != nil { label.textColor = .secondaryLabelColor }
        return cell
    }

    @objc private func toggleSelection(_ sender: NSButton) {
        setSelected(sender.tag, sender.state == .on)
    }

    private func setSelected(_ index: Int, _ isOn: Bool) {
        guard moveTask == nil, scanTask == nil, candidates.indices.contains(index), !moved.contains(index) else { return }
        if isOn { selected.insert(index) } else { selected.remove(index) }
        updateEstimate()
        if let row = visibleRows.firstIndex(of: index) { resultsBrowser.reloadItem(at: row) }
    }

    private func updateEstimate() {
        estimateLabel.stringValue = selected.isEmpty
            ? "Nothing selected"
            : "\(selected.count.formatted()) selected · \(Self.bytes(estimate(for: selected)))"
        trashButton.isEnabled = !selected.isEmpty && moveTask == nil && scanTask == nil
    }

    private func estimate(for indexes: some Sequence<Int>) -> Int64 {
        indexes.reduce(Int64(0)) { total, index in
            guard candidates.indices.contains(index) else { return total }
            let (sum, overflow) = total.addingReportingOverflow(candidates[index].allocatedBytes)
            return overflow ? Int64.max : sum
        }
    }

    @objc private func showContainers() { navigate(.containers) }

    @objc private func checkAllShown() { resultsBrowser.applyBulk(.all) }
    @objc private func checkNone() { resultsBrowser.applyBulk(.none) }

    /// Select All checks only the caches shown after filtering; nothing is checked by default.
    func resultsBrowser(_ browser: ResultsBrowser, bulk: BulkSelection) -> Bool {
        guard moveTask == nil, scanTask == nil else { return true }
        let shown = visibleRows.filter { !moved.contains($0) }
        switch bulk {
        case .all: selected.formUnion(shown)
        case .none: selected.removeAll()
        case .invert: for index in shown { if selected.contains(index) { selected.remove(index) } else { selected.insert(index) } }
        }
        updateEstimate()
        return true
    }

    // MARK: Results browser

    func resultCount(in browser: ResultsBrowser) -> Int { visibleRows.count }

    func resultItem(in browser: ResultsBrowser, at row: Int) -> ResultItem {
        let index = visibleRows[row]
        let item = candidates[index]
        return ResultItem(title: item.title, subtitle: (item.url.path as NSString).abbreviatingWithTildeInPath,
                          detail: Self.bytes(item.allocatedBytes), url: item.url,
                          isChecked: selected.contains(index), checkEnabled: moveTask == nil && scanTask == nil && !moved.contains(index),
                          badge: outcomes[index], badgeIsError: outcomes[index]?.hasPrefix("Failed:") == true)
    }

    func resultsBrowser(_ browser: ResultsBrowser, toggleCheckAt row: Int) {
        guard visibleRows.indices.contains(row) else { return }
        let index = visibleRows[row]
        setSelected(index, !selected.contains(index))
    }

    func resultsBrowser(_ browser: ResultsBrowser, activate row: Int) {
        resultsBrowser(browser, toggleCheckAt: row)
    }

    func trashAvailability(in browser: ResultsBrowser, at row: Int) -> TrashAvailability {
        guard visibleRows.indices.contains(row), moveTask == nil, scanTask == nil else { return .unavailable("A scan or move is running.") }
        return moved.contains(visibleRows[row]) ? .unavailable("Already moved to Trash.") : .available
    }

    /// Context-menu Trash moves only this item, through the same confirmation and recheck.
    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash row: Int) {
        guard visibleRows.indices.contains(row), moveTask == nil, scanTask == nil else { return }
        let index = visibleRows[row]
        let item = candidates[index]
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move “\(item.title)” to Trash?"
        alert.informativeText = "\(item.url.path)\n\n\(Self.bytes(item.allocatedBytes)) estimated. \(item.detail) Close the app that uses this cache before continuing."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        beginMove([index])
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
