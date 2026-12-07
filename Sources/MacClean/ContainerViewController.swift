import AppKit
import MacCleanCore

/// Docker and Podman cleanup: review first (read-only), then prune by category, by checked item, or
/// with "Prune All Safe". Nothing is checked until the user checks it, volumes are never part of a
/// bulk selection or of "Prune All Safe", and every prune is confirmed and re-checked against the
/// engine just before it runs.
@MainActor
final class ContainerViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate, ResultsBrowserDelegate {
    private enum Status {
        case checking
        case notRunning(String)
        case ready(ContainerInventoryReport)
        case failed(String)
        /// Saved results shown read-only: the live engine has not been found (yet), so nothing can be pruned.
        case saved(ContainerReportSnapshot, note: String)
    }

    private struct Engine {
        let name: String
        /// Nil for saved results that have not been matched to a live engine.
        let target: ContainerTarget?
        var status: Status
    }

    private enum Row {
        case engine(Int)
        case category(Int, ContainerResource.Category)
        case item(Int, ContainerResource)
        case note(String)
    }

    private struct ItemKey: Hashable {
        let engine: Int
        let category: ContainerResource.Category
        let id: String
    }

    private enum Outcome: Sendable {
        case notRunning(String)
        case ready(ContainerInventoryReport)
        case failed(String)
    }

    private let resultsBrowser = ResultsBrowser()
    private var tableView: NSTableView { resultsBrowser.tableView }
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let selectionLabel = NSTextField(labelWithString: "Nothing selected")
    private let pruneSelected = NSButton(title: "Prune Selected…", target: nil, action: nil)
    private let pruneSafe = NSButton(title: "Prune All Safe…", target: nil, action: nil)
    private let categoryMenu = NSPopUpButton(frame: .zero, pullsDown: true)

    private var engines: [Engine] = []
    private var rows: [Row] = []
    private var selected = Set<ItemKey>()
    private var categoryActions: [(engine: Int, category: ContainerResource.Category)] = []
    private var scanTask: Task<Void, Never>?
    private var pruneTask: Task<Void, Never>?
    private var resolveTask: Task<Void, Never>?
    /// Bumped by every scan so a late engine lookup for saved results cannot overwrite newer rows.
    private var epoch = 0
    private let analysis = AnalysisNote()
    private var showsSavedResults = false
    private var backup: (engines: [Engine], savedAt: Date?, wasSaved: Bool)?

    var browser: ResultsBrowser? { resultsBrowser }
    var scanTitle: String { "Refresh Engines" }
    var canScan: Bool { scanTask == nil && pruneTask == nil }
    var canCancel: Bool { scanTask != nil }

    init() { super.init(nibName: nil, bundle: nil) }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = NSView()
        buildInterface()
        // Saved results are shown as they are; only a page with nothing saved reviews the engines itself.
        if !restoreSavedResults() { performScan() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        analysis.refresh()
    }

    // MARK: Interface

    private func buildInterface() {
        let header = SectionStyle.header("Containers",
                                         subtitle: "Review what Docker Desktop, Colima and Podman machines are holding, then prune. Reviewing changes nothing; running containers and images they use are never touched.")
        SectionStyle.status(statusLabel)
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 4
        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        summaryLabel.textColor = .secondaryLabelColor
        selectionLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        selectionLabel.textColor = .secondaryLabelColor

        tableView.rowHeight = 30
        tableView.dataSource = self
        tableView.delegate = self
        for (id, title, width, minimum, maximum) in [("check", "", 28.0, 24.0, 32.0), ("item", "Item", 330.0, 120.0, 2000.0),
                                                     ("size", "Size", 90.0, 60.0, 140.0), ("detail", "Details", 260.0, 80.0, 2000.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = minimum
            column.maxWidth = maximum
            tableView.addTableColumn(column)
        }
        resultsBrowser.delegate = self
        resultsBrowser.emptyMessage = "Looking for local container engines…"
        let results = Glass.contentSurface(resultsBrowser)

        let selectAll = SectionStyle.button("All", symbol: "checklist.checked", target: self, action: #selector(checkAll))
        selectAll.toolTip = "Check every item except volumes (⌘A). Volumes must be checked one by one."
        let selectNone = SectionStyle.button("None", symbol: "checklist.unchecked", target: self, action: #selector(checkNone))
        selectNone.toolTip = "Clear every check (⇧⌘A)"
        pruneSelected.bezelStyle = .push
        pruneSelected.hasDestructiveAction = true
        pruneSelected.target = self
        pruneSelected.action = #selector(confirmPruneSelected)
        pruneSafe.bezelStyle = .push
        pruneSafe.hasDestructiveAction = true
        pruneSafe.target = self
        pruneSafe.action = #selector(confirmPruneSafe)
        pruneSafe.toolTip = "Removes dangling images, stopped containers and build cache. Never volumes or tagged images."
        categoryMenu.bezelStyle = .push
        categoryMenu.autoenablesItems = false

        let bar = NSStackView(views: [selectAll, selectNone, NSView(), selectionLabel, categoryMenu, pruneSelected, pruneSafe])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 10
        let panel = Glass.panel(bar, cornerRadius: 14, padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        let note = NSTextField(wrappingLabelWithString: "Pruning is permanent and does not use the Trash. Space freed inside a virtual machine can differ from space returned to macOS. Mac Clean never starts Docker, Colima or a Podman machine.")
        SectionStyle.secondary(note)

        let root = NSStackView(views: [header, panel, results, summaryLabel, statusLabel, analysis.label, note])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            panel.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            summaryLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            analysis.label.widthAnchor.constraint(equalTo: root.widthAnchor),
            note.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        results.setContentHuggingPriority(.defaultLow, for: .vertical)
        results.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        rebuild()
    }

    @objc private func checkAll() { resultsBrowser.applyBulk(.all) }
    @objc private func checkNone() { resultsBrowser.applyBulk(.none) }

    // MARK: Review (read-only)

    func performScan() {
        guard scanTask == nil, pruneTask == nil else { return }
        epoch += 1
        resolveTask?.cancel()
        resolveTask = nil
        // What is on screen comes back if this refresh is cancelled or reaches no engine.
        backup = analysis.savedAt == nil && engines.isEmpty ? nil : (engines, analysis.savedAt, showsSavedResults)
        engines = []
        selected.removeAll()
        resultsBrowser.emptyMessage = "Looking for local container engines…"
        statusLabel.stringValue = "Looking for local container engines…"
        rebuild()
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let targets = ContainerCleanup.targets()
            await self?.didFind(targets)
            await withTaskGroup(of: (Int, Outcome).self) { group in
                for (index, target) in targets.enumerated() {
                    group.addTask { (index, Self.review(target)) }
                }
                for await (index, outcome) in group { await self?.didReview(outcome, at: index) }
            }
            await self?.scanFinished()
        }
        SectionEvents.post()
    }

    func performCancel() {
        scanTask?.cancel()
        statusLabel.stringValue = "Cancelling…"
    }

    /// Only read-only commands: a liveness `version`, then the inventory listing.
    nonisolated private static func review(_ target: ContainerTarget) -> Outcome {
        switch ContainerCleanup.probe(target) {
        case .notRunning(let hint): return .notRunning(hint)
        case .running:
            do { return .ready(try ContainerInventory.inspect(target, isCancelled: { Task.isCancelled })) }
            catch is CancellationError { return .failed("Cancelled.") }
            catch { return .failed(error.localizedDescription) }
        }
    }

    private func didFind(_ targets: [ContainerTarget]) {
        engines = targets.map { Engine(name: $0.name, target: $0, status: .checking) }
        if targets.isEmpty {
            resultsBrowser.emptyMessage = "No local Docker Desktop, Colima or Podman machine found."
            statusLabel.stringValue = "No local engines found. Install and start one yourself; Mac Clean never starts an engine."
        } else {
            statusLabel.stringValue = "Reviewing \(targets.count.formatted()) engine\(targets.count == 1 ? "" : "s") (read-only)…"
        }
        rebuild()
    }

    private func didReview(_ outcome: Outcome, at index: Int) {
        guard engines.indices.contains(index) else { return }
        switch outcome {
        case .notRunning(let hint): engines[index].status = .notRunning(hint)
        case .ready(let report): engines[index].status = .ready(report)
        case .failed(let message): engines[index].status = .failed(message)
        }
        rebuild()
    }

    private func scanFinished() {
        let cancelled = scanTask?.isCancelled == true
        scanTask = nil
        let ready = engines.filter { if case .ready = $0.status { return true }; return false }.count
        // A cancelled refresh, or one that reached no engine, leaves the previous results on screen.
        if let before = backup, cancelled || ready == 0 {
            engines = before.engines
            selected.removeAll()
            showsSavedResults = before.wasSaved
            analysis.set(before.savedAt)
            backup = nil
            rebuild()
            statusLabel.stringValue = cancelled ? "Cancelled. Showing the previous results."
                : "No engine could be reviewed. Showing the previous results; pruning checks the engine again first."
            resultsBrowser.emptyMessage = "Nothing to review."
            SectionEvents.post()
            return
        }
        backup = nil
        if ready > 0 {
            let savedAt = Date()
            showsSavedResults = false
            analysis.set(savedAt)
            ScanCache.shared.saveInBackground(reports().map { ContainerReportSnapshot($0.report) },
                                              key: ScanCache.Key.containers, savedAt: savedAt)
        }
        statusLabel.stringValue = engines.isEmpty ? statusLabel.stringValue
            : "Reviewed \(ready.formatted()) of \(engines.count.formatted()) engine\(engines.count == 1 ? "" : "s"). Nothing is checked; check items or use a prune button."
        resultsBrowser.emptyMessage = engines.isEmpty ? resultsBrowser.emptyMessage : "Nothing to review."
        rebuild()
        SectionEvents.post()
    }

    // MARK: Saved results

    /// Shows the engines' last review without contacting them. The engine behind each saved report is
    /// found again by name with `ContainerCleanup.targets()` (the socket or endpoint identity is
    /// never saved). Until that succeeds, and for any engine not found, the rows are read-only.
    private func restoreSavedResults() -> Bool {
        guard let cached = ScanCache.shared.load([ContainerReportSnapshot].self, key: ScanCache.Key.containers),
              !cached.value.isEmpty else { return false }
        engines = cached.value.map {
            Engine(name: $0.engineName, target: nil, status: .saved($0, note: "Saved results. Looking for the engine…"))
        }
        showsSavedResults = true
        analysis.set(cached.savedAt)
        resultsBrowser.emptyMessage = "Nothing to review."
        statusLabel.stringValue = "Showing saved results. Nothing is checked; refresh to review the engines again."
        rebuild()
        epoch += 1
        let current = epoch
        resolveTask = Task.detached(priority: .userInitiated) { [weak self] in
            let targets = ContainerCleanup.targets()
            await self?.didResolve(targets, epoch: current)
        }
        SectionEvents.post()
        return true
    }

    private func didResolve(_ targets: [ContainerTarget], epoch resolved: Int) {
        guard resolved == epoch, scanTask == nil, pruneTask == nil else { return }
        resolveTask = nil
        for index in engines.indices {
            guard case .saved(let snapshot, _) = engines[index].status else { continue }
            if let target = targets.first(where: snapshot.matches) {
                if target.hasLocalEndpoint {
                    // Prune still re-inspects this engine, and skips whatever changed, before removing anything.
                    engines[index] = Engine(name: snapshot.engineName, target: target,
                                            status: .ready(ContainerInventoryReport(target: target, snapshot: snapshot)))
                } else {
                    engines[index].status = .saved(snapshot, note: "Saved results, read-only: this engine is not running. \(target.startHint)")
                }
            } else {
                engines[index].status = .saved(snapshot, note: "Saved results, read-only: this engine was not found.")
            }
        }
        rebuild()
    }

    func forgetCachedResults() {
        guard showsSavedResults, scanTask == nil, pruneTask == nil else { return }
        epoch += 1
        resolveTask?.cancel()
        resolveTask = nil
        showsSavedResults = false
        engines = []
        selected.removeAll()
        analysis.set(nil)
        resultsBrowser.emptyMessage = "Choose Refresh Engines in the toolbar to review local engines."
        statusLabel.stringValue = "Choose Refresh Engines in the toolbar to review local engines."
        rebuild()
        SectionEvents.post()
    }

    // MARK: Rows and selection

    /// Only an engine that is live (or matched to a live one) can have items checked or pruned.
    private func isActionable(_ index: Int) -> Bool {
        guard engines.indices.contains(index), case .ready = engines[index].status else { return false }
        return true
    }

    private func resources(of engine: Engine, in category: ContainerResource.Category) -> [ContainerResource] {
        switch engine.status {
        case .ready(let report): ContainerPrunePlanner.resources(in: category, of: report)
        case .saved(let snapshot, _): snapshot.resources.filter { $0.category == category }
        default: []
        }
    }

    private var isIdle: Bool { scanTask == nil && pruneTask == nil }

    private func reports() -> [(index: Int, report: ContainerInventoryReport)] {
        engines.enumerated().compactMap { index, engine in
            if case .ready(let report) = engine.status { return (index, report) }
            return nil
        }
    }

    private func rebuild() {
        var built: [Row] = []
        var actions: [(Int, ContainerResource.Category)] = []
        for (index, engine) in engines.enumerated() {
            built.append(.engine(index))
            switch engine.status {
            case .checking, .notRunning, .failed: break
            case .ready(let report):
                for category in ContainerResource.Category.allCases {
                    let items = ContainerPrunePlanner.resources(in: category, of: report)
                    guard !items.isEmpty else { continue }
                    built.append(.category(index, category))
                    built += items.map { .item(index, $0) }
                    actions.append((index, category))
                }
                if report.resources.isEmpty { built.append(.note("Nothing to clean up in \(engine.name).")) }
            case .saved(let snapshot, _):
                for category in ContainerResource.Category.allCases {
                    let items = snapshot.resources.filter { $0.category == category }
                    guard !items.isEmpty else { continue }
                    built.append(.category(index, category))
                    built += items.map { .item(index, $0) }
                }
                if snapshot.resources.isEmpty { built.append(.note("Nothing to clean up in \(engine.name).")) }
            }
        }
        rows = built
        categoryActions = actions
        // Drop checks for items that no longer exist after a refresh.
        let existing = Set(rows.compactMap { row -> ItemKey? in
            if case .item(let index, let resource) = row { return ItemKey(engine: index, category: resource.category, id: resource.id) }
            return nil
        })
        selected.formIntersection(existing)
        resultsBrowser.reloadData()
        rebuildCategoryMenu()
        updateSummary()
    }

    private func rebuildCategoryMenu() {
        categoryMenu.removeAllItems()
        categoryMenu.addItem(withTitle: "Prune Category")
        let multiple = engines.count > 1
        for (position, action) in categoryActions.enumerated() {
            guard case .ready(let report) = engines[action.engine].status else { continue }
            let items = ContainerPrunePlanner.resources(in: action.category, of: report)
            let prefix = multiple ? engines[action.engine].name + " · " : ""
            let item = NSMenuItem(title: "\(prefix)\(action.category.rawValue) (\(items.count.formatted()) · \(ContainerPrunePlanner.sizeText(items)))…",
                                  action: #selector(confirmPruneCategory(_:)), keyEquivalent: "")
            item.target = self
            item.tag = position
            categoryMenu.menu?.addItem(item)
        }
    }

    private func resources(for keys: Set<ItemKey>) -> [(engine: Int, resource: ContainerResource)] {
        rows.compactMap { row in
            if case .item(let index, let resource) = row,
               keys.contains(ItemKey(engine: index, category: resource.category, id: resource.id)) { return (index, resource) }
            return nil
        }
    }

    private func updateSummary() {
        let all = reports().flatMap { $0.report.resources }
        let safe = reports().flatMap { ContainerPrunePlanner.safeResources(in: $0.report) }
        summaryLabel.stringValue = all.isEmpty ? "" :
            "Reclaimable: \(ContainerPrunePlanner.sizeText(all)) in all · \(ContainerPrunePlanner.sizeText(safe)) in the safe categories"
        let chosen = resources(for: selected).map(\.resource)
        selectionLabel.stringValue = chosen.isEmpty ? "Nothing selected"
            : "\(chosen.count.formatted()) selected · \(ContainerPrunePlanner.sizeText(chosen))"
        pruneSelected.isEnabled = isIdle && !chosen.isEmpty
        pruneSafe.isEnabled = isIdle && !safe.isEmpty
        categoryMenu.isEnabled = isIdle && !categoryActions.isEmpty
        SectionEvents.post()
    }

    /// Select All / None / Invert act on the checks of items, never on volumes: those are checked one
    /// at a time (or pruned through their own category), because they may hold data.
    func resultsBrowser(_ browser: ResultsBrowser, bulk: BulkSelection) -> Bool {
        guard isIdle else { return true }
        let candidates: [ItemKey] = rows.compactMap { row in
            if case .item(let index, let resource) = row, resource.category != .unusedVolume, isActionable(index) {
                return ItemKey(engine: index, category: resource.category, id: resource.id)
            }
            return nil
        }
        switch bulk {
        case .all: selected.formUnion(candidates)
        case .none: selected.removeAll()
        case .invert: for key in candidates { if selected.contains(key) { selected.remove(key) } else { selected.insert(key) } }
        }
        updateSummary()
        return true
    }

    private func setChecked(_ keys: [ItemKey], _ on: Bool) {
        guard isIdle else { return }
        if on { selected.formUnion(keys) } else { selected.subtract(keys) }
        resultsBrowser.reloadData()
        updateSummary()
    }

    private func keys(engine: Int, category: ContainerResource.Category) -> [ItemKey] {
        rows.compactMap { row in
            if case .item(let index, let resource) = row, index == engine, resource.category == category {
                return ItemKey(engine: index, category: category, id: resource.id)
            }
            return nil
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let id = tableColumn?.identifier else { return nil }
        let item = describe(rows[row])
        if id.rawValue == "check" {
            guard let state = item.checkState else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("check")
            let checkbox = (tableView.makeView(withIdentifier: identifier, owner: self) as? NSButton)
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleCheck(_:)))
            checkbox.identifier = identifier
            checkbox.tag = row
            checkbox.allowsMixedState = true
            checkbox.state = state
            checkbox.isEnabled = isIdle
            checkbox.setAccessibilityLabel("Select \(item.title)")
            return checkbox
        }
        let cell = tableView.reusableLabelCell(id, owner: self, wraps: false)
        guard let label = cell.textField else { return nil }
        label.lineBreakMode = id.rawValue == "item" ? .byTruncatingMiddle : .byTruncatingTail
        label.font = id.rawValue == "size" ? .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            : .systemFont(ofSize: 12.5, weight: item.isHeader ? .semibold : .regular)
        switch id.rawValue {
        case "item": label.stringValue = item.title
        case "size": label.stringValue = item.size
        default: label.stringValue = item.detail
        }
        cell.toolTip = id.rawValue == "detail" ? item.detail : item.title
        if item.isError { label.textColor = .systemRed } else if item.isHeader && id.rawValue != "item" { label.textColor = .secondaryLabelColor }
        return cell
    }

    @objc private func toggleCheck(_ sender: NSButton) {
        resultsBrowser(resultsBrowser, toggleCheckAt: sender.tag)
    }

    private struct Presentation {
        var title: String
        var size = ""
        var detail = ""
        var checkState: NSControl.StateValue?
        var isHeader = false
        var isError = false
    }

    private func describe(_ row: Row) -> Presentation {
        switch row {
        case .engine(let index):
            let engine = engines[index]
            switch engine.status {
            case .checking: return Presentation(title: engine.name, detail: "Checking…", isHeader: true)
            case .notRunning(let hint): return Presentation(title: engine.name + " — not running", detail: hint, isHeader: true)
            case .failed(let message): return Presentation(title: engine.name, detail: message, isHeader: true, isError: true)
            case .saved(let snapshot, let note):
                return Presentation(title: engine.name, size: ContainerPrunePlanner.sizeText(snapshot.resources), detail: note, isHeader: true)
            case .ready(let report):
                let running = report.runningContainers
                return Presentation(title: engine.name,
                                    size: ContainerPrunePlanner.sizeText(report.resources),
                                    detail: "\(running.formatted()) running container\(running == 1 ? "" : "s") are left alone",
                                    isHeader: true)
            }
        case .category(let index, let category):
            let items = resources(of: engines[index], in: category)
            guard isActionable(index) else {
                return Presentation(title: "\(category.rawValue) (\(items.count.formatted()))",
                                    size: ContainerPrunePlanner.sizeText(items), detail: "Read-only: saved results", isHeader: true)
            }
            let keys = keys(engine: index, category: category)
            let checked = keys.filter(selected.contains).count
            let state: NSControl.StateValue = checked == 0 ? .off : (checked == keys.count ? .on : .mixed)
            let safety: String
            switch category {
            case .unusedVolume: safety = "May hold data — confirmed separately, never in Prune All Safe"
            case .unusedImage: safety = "Tagged images not used by any container — not in Prune All Safe"
            default: safety = "Included in Prune All Safe"
            }
            return Presentation(title: "\(category.rawValue) (\(items.count.formatted()))",
                                size: ContainerPrunePlanner.sizeText(items), detail: safety, checkState: state, isHeader: true)
        case .item(let index, let resource):
            let key = ItemKey(engine: index, category: resource.category, id: resource.id)
            return Presentation(title: "    " + resource.name,
                                size: resource.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—",
                                detail: resource.detail,
                                checkState: isActionable(index) ? (selected.contains(key) ? .on : .off) : nil)
        case .note(let text):
            return Presentation(title: "    " + text)
        }
    }

    // MARK: Results browser

    func resultCount(in browser: ResultsBrowser) -> Int { rows.count }

    func resultItem(in browser: ResultsBrowser, at index: Int) -> ResultItem {
        let item = describe(rows[index])
        return ResultItem(title: item.title.trimmingCharacters(in: .whitespaces), subtitle: item.detail, detail: item.size, url: nil,
                          isChecked: item.checkState.map { $0 == .on }, checkEnabled: isIdle,
                          symbol: item.isHeader ? "shippingbox" : "cube")
    }

    func resultsBrowser(_ browser: ResultsBrowser, toggleCheckAt row: Int) {
        guard isIdle, rows.indices.contains(row) else { return }
        switch rows[row] {
        case .item(let index, let resource):
            guard isActionable(index) else { return }
            let key = ItemKey(engine: index, category: resource.category, id: resource.id)
            setChecked([key], !selected.contains(key))
        case .category(let index, let category):
            guard isActionable(index) else { return }
            let keys = keys(engine: index, category: category)
            setChecked(keys, !keys.allSatisfy(selected.contains))
        default: break
        }
    }

    func resultsBrowser(_ browser: ResultsBrowser, activate row: Int) {
        resultsBrowser(browser, toggleCheckAt: row)
    }

    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem] {
        guard rows.indices.contains(index) else { return [] }
        var target: (Int, ContainerResource.Category)?
        switch rows[index] {
        case .category(let engine, let category): target = (engine, category)
        case .item(let engine, let resource): target = (engine, resource.category)
        default: break
        }
        guard let (engine, category) = target, let position = categoryActions.firstIndex(where: { $0.engine == engine && $0.category == category })
        else { return [] }
        let item = NSMenuItem(title: "Prune \(category.rawValue)…", action: #selector(confirmPruneCategory(_:)), keyEquivalent: "")
        item.target = self
        item.tag = position
        item.isEnabled = isIdle
        return [item]
    }

    // MARK: Pruning

    @objc private func confirmPruneSelected() {
        let chosen = resources(for: selected)
        prune(chosen, summary: "the \(chosen.count.formatted()) checked item\(chosen.count == 1 ? "" : "s")")
    }

    @objc private func confirmPruneSafe() {
        let safe = reports().flatMap { entry in
            ContainerPrunePlanner.safeResources(in: entry.report).map { (engine: entry.index, resource: $0) }
        }
        prune(safe, summary: "everything safe to prune")
    }

    @objc private func confirmPruneCategory(_ sender: NSMenuItem) {
        guard categoryActions.indices.contains(sender.tag) else { return }
        let action = categoryActions[sender.tag]
        guard case .ready(let report) = engines[action.engine].status else { return }
        let items = ContainerPrunePlanner.resources(in: action.category, of: report).map { (engine: action.engine, resource: $0) }
        prune(items, summary: action.category.rawValue.lowercased())
    }

    private func prune(_ items: [(engine: Int, resource: ContainerResource)], summary: String) {
        guard isIdle, !items.isEmpty else { return }
        let regular = items.filter { $0.resource.category != .unusedVolume }
        let volumes = items.filter { $0.resource.category == .unusedVolume }
        var approved: [(engine: Int, resource: ContainerResource)] = []
        var volumesConfirmed = false
        if !regular.isEmpty, confirmRegular(regular, summary: summary) { approved += regular }
        // Volumes always get their own alert, even when they were part of a larger selection.
        if !volumes.isEmpty, confirmVolumes(volumes) { approved += volumes; volumesConfirmed = true }
        guard !approved.isEmpty else {
            statusLabel.stringValue = "Nothing was removed."
            return
        }

        var grouped: [Int: [ContainerResource]] = [:]
        for item in approved { grouped[item.engine, default: []].append(item.resource) }
        let jobs: [(index: Int, report: ContainerInventoryReport, resources: [ContainerResource])] = grouped.keys.sorted().compactMap { index in
            guard case .ready(let report) = engines[index].status, let resources = grouped[index] else { return nil }
            return (index, report, resources)
        }
        statusLabel.stringValue = "Re-checking the engine, then removing…"
        pruneTask = Task.detached(priority: .userInitiated) { [weak self] in
            var lines: [String] = []
            var updates: [(Int, ContainerInventoryReport?)] = []
            var removed = 0
            var freed: Int64 = 0
            for job in jobs {
                do {
                    let result = try ContainerInventory.remove(job.resources, from: job.report, volumesConfirmed: volumesConfirmed)
                    removed += result.removed
                    freed += result.removedBytes
                    if result.skipped > 0 {
                        lines.append("\(job.report.target.name): skipped \(result.skipped) that changed (\(result.skippedNames.prefix(5).joined(separator: ", "))\(result.skipped > 5 ? ", …" : ""))")
                    }
                    for failure in result.failures.prefix(3) { lines.append("\(job.report.target.name): \(failure)") }
                    if result.failures.count > 3 { lines.append("…and \(result.failures.count - 3) more failures") }
                    updates.append((job.index, result.after))
                } catch {
                    lines.append("\(job.report.target.name): \(error.localizedDescription)")
                    updates.append((job.index, nil))
                }
            }
            await self?.pruneFinished(removed: removed, freed: freed, notes: lines, updates: updates)
        }
        updateSummary()
        resultsBrowser.reloadData()
    }

    private func pruneFinished(removed: Int, freed: Int64, notes: [String], updates: [(Int, ContainerInventoryReport?)]) {
        pruneTask = nil
        for (index, report) in updates where engines.indices.contains(index) {
            if let report { engines[index].status = .ready(report) }
            else { engines[index].status = .failed("Refresh to review this engine again.") }
            selected = selected.filter { $0.engine != index }
        }
        let freedText = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
        statusLabel.stringValue = (["Removed \(removed.formatted()) item\(removed == 1 ? "" : "s") (about \(freedText) where sizes are known)."] + notes)
            .joined(separator: "\n")
        rebuild()
    }

    private func confirmRegular(_ items: [(engine: Int, resource: ContainerResource)], summary: String) -> Bool {
        let multiple = Set(items.map(\.engine)).count > 1
        let lines = items.map { item in
            (multiple ? engines[item.engine].name + " · " : "") + ContainerPrunePlanner.line(for: item.resource)
        }
        let engineNames = Set(items.map { engines[$0.engine].name }).sorted().joined(separator: ", ")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Permanently remove \(items.count.formatted()) item\(items.count == 1 ? "" : "s") from \(engineNames)?"
        alert.informativeText = """
        This is permanent. Nothing goes through the Trash and it cannot be undone.

        Removing \(summary):
        \(ContainerPrunePlanner.listing(lines))

        Space to be reclaimed: \(ContainerPrunePlanner.sizeText(items.map(\.resource))). Before removing, Mac Clean checks the engine again and skips anything that has started running or become used.
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func confirmVolumes(_ items: [(engine: Int, resource: ContainerResource)]) -> Bool {
        let multiple = Set(items.map(\.engine)).count > 1
        let lines = items.map { item in
            (multiple ? engines[item.engine].name + " · " : "") + ContainerPrunePlanner.line(for: item.resource)
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Volumes may hold data. Permanently delete \(items.count.formatted()) volume\(items.count == 1 ? "" : "s")?"
        alert.informativeText = """
        Volumes often contain databases, uploads and other data that exists nowhere else. Deleting one is permanent, does not go through the Trash, and cannot be undone. Only volumes no container uses are listed, but "unused" does not mean "unimportant".

        Volumes to delete:
        \(ContainerPrunePlanner.listing(lines))
        """
        alert.addButton(withTitle: "Keep Volumes")
        alert.addButton(withTitle: "Delete Volumes").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
