import AppKit
import Foundation
import MacCleanCore

/// Applications page: installed apps with their sizes and leftovers. Rows are display snapshots
/// (`AppSnapshot`) whether they come from a scan or from the saved results; nothing is ever moved
/// from a snapshot. Uninstalling and clearing a cache first rescan the chosen apps and act on
/// those fresh `InstalledApp` values (see `AppInventory.resolve`).
@MainActor
final class ApplicationsViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate, ResultsBrowserDelegate {
    private static let unusedDays = 90

    // MARK: Interface

    private let resultsBrowser = ResultsBrowser()
    private var tableView: NSTableView { resultsBrowser.tableView }
    private let leftoverTable = NSTableView()
    private let leftoverTitle = NSTextField(labelWithString: "Leftovers")
    private let leftoverHint = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "Choose Scan Applications in the toolbar to list installed apps.")
    private let selectionLabel = NSTextField(labelWithString: "Nothing selected")
    private lazy var uninstallButton: NSButton = {
        let button = SectionStyle.button("Uninstall…", symbol: "trash", target: self, action: #selector(uninstallChecked))
        button.hasDestructiveAction = true
        button.isEnabled = false
        button.toolTip = "Move the checked apps and their chosen leftovers to the Trash. You can restore them from there."
        return button
    }()
    private let analysis = AnalysisNote()

    // MARK: State

    private var apps: [AppSnapshot] = []
    private var visible: [Int] = []
    private var search = ""
    /// Ids of the apps whose checkbox is on. Empty after every scan.
    private var checked = Set<String>()
    /// Per app id, per leftover path: the person's choice. Kept while the page lives; a path with no
    /// entry uses `AppInventory.defaultLeftoverSelection`.
    private var leftoverChoice: [String: [String: Bool]] = [:]
    private var detailID: String?
    private var scanTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var showsSavedResults = false
    private var contextID: String?
    private var contextSelection: [String] = []

    var browser: ResultsBrowser? { resultsBrowser }
    var scanTitle: String { analysis.savedAt == nil ? "Scan Applications" : "Refresh Applications" }
    var canScan: Bool { scanTask == nil && actionTask == nil }
    var canCancel: Bool { scanTask != nil && scanTask?.isCancelled == false }
    var sortKeys: [(SortKey, String)] { [(.name, "Name"), (.size, "Size"), (.date, "Last Used")] }
    private(set) var sortOrder: SortOrder? = SortOrder(key: .size, ascending: false)

    private var isBusy: Bool { scanTask != nil || actionTask != nil }

    func applySort(_ order: SortOrder) {
        sortOrder = order
        refilter()
    }

    func applySearch(_ text: String) {
        search = text
        refilter()
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(exclusionsChanged), name: ExclusionStore.didChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = NSView()
        buildInterface()
        restoreSavedResults()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        analysis.refresh()
    }

    private func buildInterface() {
        let header = SectionStyle.header("Applications", subtitle: "Installed apps with the data kept under their bundle identifier. Uninstalling moves the app and the leftovers you choose to the Trash.")
        SectionStyle.status(statusLabel)
        selectionLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        selectionLabel.textColor = .secondaryLabelColor
        selectionLabel.lineBreakMode = .byTruncatingTail
        selectionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tableView.rowHeight = 40
        tableView.dataSource = self
        tableView.delegate = self
        addColumn(tableView, "check", title: "", width: 28)
        addColumn(tableView, "app", title: "Application", width: 300)
        addColumn(tableView, "size", title: "Total size", width: 90)
        addColumn(tableView, "used", title: "Last used", width: 110)
        addColumn(tableView, "note", title: "Notes", width: 200)
        resultsBrowser.delegate = self
        resultsBrowser.emptyMessage = "Choose Scan Applications in the toolbar to list installed apps."
        resultsBrowser.addSelectionObserver { [weak self] in self?.updateDetail() }
        let results = Glass.contentSurface(resultsBrowser)

        let selectAll = SectionStyle.button("All", symbol: "checklist.checked", target: self, action: #selector(checkAllShown))
        selectAll.toolTip = "Check every app shown that can be uninstalled (⌘A)"
        let selectNone = SectionStyle.button("None", symbol: "checklist.unchecked", target: self, action: #selector(checkNone))
        selectNone.toolTip = "Clear the checks (⇧⌘A)"
        let actionBar = NSStackView(views: [selectAll, selectNone, NSView(), selectionLabel, uninstallButton])
        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 10
        let actionPanel = Glass.panel(actionBar, cornerRadius: 14, padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))

        leftoverTable.dataSource = self
        leftoverTable.delegate = self
        leftoverTable.rowHeight = 24
        leftoverTable.style = .inset
        leftoverTable.backgroundColor = .clear
        leftoverTable.allowsMultipleSelection = false
        addColumn(leftoverTable, "lcheck", title: "", width: 28)
        addColumn(leftoverTable, "lkind", title: "Kind", width: 150)
        addColumn(leftoverTable, "lpath", title: "Path", width: 380)
        addColumn(leftoverTable, "lsize", title: "Size", width: 90)
        let leftoverScroll = NSScrollView()
        leftoverScroll.documentView = leftoverTable
        leftoverScroll.hasVerticalScroller = true
        leftoverScroll.autohidesScrollers = true
        leftoverScroll.drawsBackground = false
        leftoverScroll.borderType = .noBorder
        leftoverTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        SectionStyle.secondary(leftoverHint)
        leftoverHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let leftoverSurface = Glass.contentSurface(leftoverScroll)
        let detail = NSStackView(views: [leftoverTitle, leftoverHint, leftoverSurface])
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.spacing = 6

        let root = NSStackView(views: [header, actionPanel, results, detail, statusLabel, analysis.label])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            actionPanel.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.widthAnchor.constraint(equalTo: root.widthAnchor),
            results.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            detail.widthAnchor.constraint(equalTo: root.widthAnchor),
            leftoverSurface.widthAnchor.constraint(equalTo: detail.widthAnchor),
            leftoverSurface.heightAnchor.constraint(equalToConstant: 140),
            statusLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            analysis.label.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        results.setContentHuggingPriority(.defaultLow, for: .vertical)
        results.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        updateDetail()
        updateSummary()
    }

    private func addColumn(_ table: NSTableView, _ id: String, title: String, width: CGFloat) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        if id.hasSuffix("check") { column.minWidth = 24; column.maxWidth = 32 }
        table.addTableColumn(column)
    }

    // MARK: Scanning

    nonisolated private static func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    func performScan() {
        guard canScan else { return }
        let running = Self.runningBundleIDs()
        statusLabel.stringValue = analysis.savedAt == nil ? "Scanning applications…" : "Refreshing applications…"
        if apps.isEmpty { resultsBrowser.emptyMessage = "Scanning applications…" }
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<[AppSnapshot], Error>
            do {
                let found = try AppInventory.scan(runningBundleIDs: running, isCancelled: { Task.isCancelled })
                result = .success(found.map(AppSnapshot.init))
            } catch { result = .failure(error) }
            await self?.finishScan(result)
        }
        updateSummary()
        SectionEvents.post()
    }

    func performCancel() {
        scanTask?.cancel()
        statusLabel.stringValue = "Cancelling…"
        SectionEvents.post()
    }

    private func finishScan(_ result: Result<[AppSnapshot], Error>) {
        scanTask = nil
        resultsBrowser.emptyMessage = "No applications found."
        switch result {
        case .success(let found):
            let savedAt = Date()
            apps = found
            checked.removeAll()
            showsSavedResults = false
            let unused = found.filter { $0.isUnused(now: savedAt, days: Self.unusedDays) && $0.protection == nil }.count
            statusLabel.stringValue = "Found \(found.count.formatted()) applications · \(unused.formatted()) not used in \(Self.unusedDays)+ days. Nothing is checked until you choose."
            analysis.set(savedAt)
            ScanCache.shared.saveInBackground(found, key: ScanCache.Key.applications, savedAt: savedAt)
        case .failure(let error):
            let cancelled = error is CancellationError
            statusLabel.stringValue = (cancelled ? "Scan cancelled." : "Scan failed: \(error.localizedDescription).")
                + (apps.isEmpty ? "" : " Showing the previous results.")
        }
        refilter()
        SectionEvents.post()
    }

    // MARK: Saved results

    /// Shows the last scan without scanning again. Apps whose bundle is gone are dropped and the
    /// protection reason is recomputed. Nothing here can be acted on without a fresh scan.
    private func restoreSavedResults() {
        guard let cached = ScanCache.shared.load([AppSnapshot].self, key: ScanCache.Key.applications) else { return }
        let running = Self.runningBundleIDs()
        apps = cached.value.removingMissing().map { $0.refreshingProtection(runningBundleIDs: running) }
        showsSavedResults = true
        resultsBrowser.emptyMessage = "No applications found."
        statusLabel.stringValue = "Showing \(apps.count.formatted()) saved applications. Each app is rechecked before anything is moved."
        analysis.set(cached.savedAt)
        refilter()
        SectionEvents.post()
    }

    func forgetCachedResults() {
        guard showsSavedResults, !isBusy else { return }
        showsSavedResults = false
        apps = []
        checked.removeAll()
        analysis.set(nil)
        resultsBrowser.emptyMessage = "Choose Scan Applications in the toolbar to list installed apps."
        statusLabel.stringValue = "Choose Scan Applications in the toolbar to list installed apps."
        refilter()
        SectionEvents.post()
    }

    private func saveSnapshot() {
        ScanCache.shared.saveInBackground(apps, key: ScanCache.Key.applications, savedAt: analysis.savedAt ?? Date())
    }

    // MARK: Filtering and sorting

    @objc private func exclusionsChanged() { refilter() }

    private func refilter() {
        let exclusions = ExclusionStore.shared
        visible = apps.indices.filter { index in
            let app = apps[index]
            return !exclusions.excludes(app.url) && ResultSearch.matches(search, [app.name, app.bundleID])
        }
        if let order = sortOrder {
            visible.sort { l, r in
                let a = apps[l], b = apps[r]
                switch order.key {
                case .size: if let result = order.compare(a.totalBytes, b.totalBytes) { return result }
                case .date: if let result = order.compare(a.lastUsed, b.lastUsed) { return result }
                case .name: if a.name != b.name { return order.compareNames(a.name, b.name) }
                default: break
                }
                if a.name != b.name { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
                return a.path < b.path
            }
        }
        // Hidden apps cannot stay checked.
        let hiddenByExclusion = apps.filter { ExclusionStore.shared.excludes($0.url) }.map(\.id)
        checked.subtract(hiddenByExclusion)
        checked.formIntersection(apps.map(\.id))
        guard isViewLoaded else { return }
        resultsBrowser.reloadData()
        updateSummary()
        updateDetail()
    }

    // MARK: Selection and summary

    private func app(withID id: String) -> AppSnapshot? { apps.first { $0.id == id } }

    private func isLeftoverChecked(_ app: AppSnapshot, _ item: AppSnapshot.Related) -> Bool {
        if let choice = leftoverChoice[app.id]?[item.path] { return choice }
        return AppInventory.defaultLeftoverSelection(app.related).contains(item.path)
    }

    private func chosenLeftovers(of app: AppSnapshot) -> [AppSnapshot.Related] {
        app.related.filter { isLeftoverChecked(app, $0) }
    }

    private func bytes(toRemove app: AppSnapshot) -> Int64 {
        chosenLeftovers(of: app).reduce(app.appBytes ?? 0) { $0 &+ ($1.bytes ?? 0) }
    }

    private func updateSummary() {
        let chosen = apps.filter { checked.contains($0.id) }
        if chosen.isEmpty {
            selectionLabel.stringValue = "Nothing selected"
        } else {
            let total = chosen.reduce(Int64(0)) { $0 &+ bytes(toRemove: $1) }
            selectionLabel.stringValue = "\(chosen.count.formatted()) selected · \(SectionStyle.bytes(total))"
        }
        uninstallButton.isEnabled = !chosen.isEmpty && !isBusy
    }

    @objc private func checkAllShown() { resultsBrowser.applyBulk(.all) }
    @objc private func checkNone() { resultsBrowser.applyBulk(.none) }

    /// Select All / None / Invert act on the apps shown that can be uninstalled. Nothing is checked by default.
    func resultsBrowser(_ browser: ResultsBrowser, bulk: BulkSelection) -> Bool {
        guard !isBusy else { return true }
        let shown = visible.map { apps[$0] }.filter { $0.protection == nil }.map(\.id)
        switch bulk {
        case .all: checked.formUnion(shown)
        case .none: checked.removeAll()
        case .invert: for id in shown { if checked.contains(id) { checked.remove(id) } else { checked.insert(id) } }
        }
        updateSummary()
        return true
    }

    // MARK: Leftover detail

    private func updateDetail() {
        guard isViewLoaded else { return }
        let count = visible.count
        if let row = resultsBrowser.selectedIndex, row < count { detailID = apps[visible[row]].id } else { detailID = nil }
        if let id = detailID, let app = app(withID: id) {
            leftoverTitle.stringValue = "Leftovers for \(app.name)"
            if app.protection != nil {
                leftoverHint.stringValue = "This app cannot be uninstalled here (\(app.protection ?? "")). Its leftovers are shown for reference."
            } else if app.related.isEmpty {
                leftoverHint.stringValue = "No leftover files were found under this app’s bundle identifier."
            } else {
                leftoverHint.stringValue = "Checked items go to the Trash with the app. Items that may hold your data start unchecked."
            }
        } else {
            leftoverTitle.stringValue = "Leftovers"
            leftoverHint.stringValue = "Select an app to review the files it keeps outside its bundle."
        }
        leftoverTable.reloadData()
    }

    private var detailApp: AppSnapshot? { detailID.flatMap { app(withID: $0) } }

    @objc private func toggleLeftover(_ sender: NSButton) {
        guard let app = detailApp, app.protection == nil, !isBusy, app.related.indices.contains(sender.tag) else { return }
        leftoverChoice[app.id, default: [:]][app.related[sender.tag].path] = sender.state == .on
        updateSummary()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === leftoverTable ? (detailApp?.related.count ?? 0) : visible.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier else { return nil }
        if tableView === leftoverTable { return leftoverCell(id, row: row) }
        guard visible.indices.contains(row) else { return nil }
        let app = apps[visible[row]]
        switch id.rawValue {
        case "check":
            let checkbox = (tableView.makeView(withIdentifier: id, owner: self) as? NSButton)
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleApp(_:)))
            checkbox.identifier = id
            checkbox.tag = row
            checkbox.state = checked.contains(app.id) ? .on : .off
            checkbox.isHidden = app.protection != nil
            checkbox.isEnabled = !isBusy
            checkbox.setAccessibilityLabel("Select \(app.name)")
            return checkbox
        case "app":
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? AppCellView) ?? AppCellView(identifier: id)
            cell.configure(icon: Self.icon(for: app.url), name: app.name,
                           detail: [app.version, app.bundleID].compactMap { $0 }.joined(separator: " · "))
            cell.toolTip = app.path
            return cell
        default:
            let cell = tableView.reusableLabelCell(id, owner: self)
            guard let label = cell.textField else { return nil }
            label.lineBreakMode = .byTruncatingTail
            label.font = id.rawValue == "size" ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 12.5)
            switch id.rawValue {
            case "size":
                label.stringValue = SectionStyle.bytes(app.totalBytes)
                cell.toolTip = "App \(SectionStyle.bytes(app.appBytes ?? 0)) + leftovers \(SectionStyle.bytes(app.relatedBytes))"
            case "used": label.stringValue = Self.lastUsedText(app)
            case "note":
                label.stringValue = Self.note(for: app) ?? ""
                label.textColor = app.protection != nil ? .systemOrange : .secondaryLabelColor
                cell.toolTip = label.stringValue
            default: break
            }
            return cell
        }
    }

    private func leftoverCell(_ id: NSUserInterfaceItemIdentifier, row: Int) -> NSView? {
        guard let app = detailApp, app.related.indices.contains(row) else { return nil }
        let item = app.related[row]
        switch id.rawValue {
        case "lcheck":
            let checkbox = (leftoverTable.makeView(withIdentifier: id, owner: self) as? NSButton)
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleLeftover(_:)))
            checkbox.identifier = id
            checkbox.tag = row
            checkbox.state = isLeftoverChecked(app, item) ? .on : .off
            checkbox.isEnabled = app.protection == nil && !isBusy
            checkbox.setAccessibilityLabel("Move \(item.kind.rawValue) to the Trash")
            return checkbox
        default:
            let cell = leftoverTable.reusableLabelCell(id, owner: self)
            guard let label = cell.textField else { return nil }
            label.font = id.rawValue == "lsize" ? .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular) : .systemFont(ofSize: 12.5)
            label.lineBreakMode = id.rawValue == "lpath" ? .byTruncatingMiddle : .byTruncatingTail
            switch id.rawValue {
            case "lkind":
                label.stringValue = item.kind.rawValue + (item.kind.holdsUserData ? " · your data" : "")
            case "lpath":
                label.stringValue = (item.path as NSString).abbreviatingWithTildeInPath
                cell.toolTip = item.path
            case "lsize": label.stringValue = item.bytes.map(SectionStyle.bytes) ?? "—"
            default: break
            }
            return cell
        }
    }

    @objc private func toggleApp(_ sender: NSButton) {
        guard visible.indices.contains(sender.tag) else { return }
        setChecked(apps[visible[sender.tag]], sender.state == .on)
    }

    private func setChecked(_ app: AppSnapshot, _ isOn: Bool) {
        guard !isBusy, app.protection == nil else { return }
        if isOn { checked.insert(app.id) } else { checked.remove(app.id) }
        updateSummary()
        if let row = visible.firstIndex(where: { apps[$0].id == app.id }) { resultsBrowser.reloadItem(at: row) }
    }

    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 512
        return cache
    }()

    private static func icon(for url: URL) -> NSImage {
        if let cached = icons.object(forKey: url.path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        icons.setObject(image, forKey: url.path as NSString)
        return image
    }

    private static func lastUsedText(_ app: AppSnapshot) -> String {
        app.lastUsed.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "—"
    }

    /// The badge text: why the app is protected, and whether it has not been used for a long time.
    private static func note(for app: AppSnapshot) -> String? {
        var parts: [String] = []
        if let protection = app.protection { parts.append(protection) }
        else if app.isUnused(now: Date(), days: unusedDays) {
            parts.append(app.lastUsed == nil ? "No use recorded" : "Not used in \(unusedDays)+ days")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Results browser

    func resultCount(in browser: ResultsBrowser) -> Int { visible.count }

    func resultItem(in browser: ResultsBrowser, at index: Int) -> ResultItem {
        let app = apps[visible[index]]
        let note = Self.note(for: app)
        return ResultItem(title: app.name, subtitle: app.version ?? app.bundleID, detail: SectionStyle.bytes(app.totalBytes),
                          url: app.url, isChecked: app.protection == nil ? checked.contains(app.id) : nil,
                          checkEnabled: !isBusy, badge: note, badgeIsError: false, bytes: app.totalBytes)
    }

    func resultsBrowser(_ browser: ResultsBrowser, toggleCheckAt index: Int) {
        guard visible.indices.contains(index) else { return }
        let app = apps[visible[index]]
        setChecked(app, !checked.contains(app.id))
    }

    func resultsBrowser(_ browser: ResultsBrowser, activate index: Int) {
        resultsBrowser(browser, toggleCheckAt: index)
    }

    func trashAvailability(in browser: ResultsBrowser, at index: Int) -> TrashAvailability {
        .unavailable("Use Uninstall… to move an app and its leftovers to the Trash.")
    }

    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem] {
        guard visible.indices.contains(index) else { return [] }
        let app = apps[visible[index]]
        contextID = app.id
        contextSelection = browser.selectedIndexes.filter { visible.indices.contains($0) }.map { apps[visible[$0]].id }
        let removable = contextSelection.compactMap(app(withID:)).filter { $0.protection == nil }

        let cache = menuItem("Clear Cache…", "sparkles", #selector(clearCache),
                             enabled: !isBusy && app.protection == nil && app.cache != nil)
        if app.protection != nil { cache.toolTip = "This app is protected: \(app.protection ?? "")." }
        else if app.cache == nil { cache.toolTip = "No cache folder was found for this app." }
        let uninstall = menuItem(removable.count > 1 ? "Uninstall \(removable.count) Apps…" : "Uninstall…", "trash",
                                 #selector(uninstallContext), enabled: !isBusy && !removable.isEmpty)
        if removable.isEmpty { uninstall.toolTip = app.protection.map { "This app is protected: \($0)." } }
        return [cache, uninstall]
    }

    private func menuItem(_ title: String, _ symbol: String, _ action: Selector, enabled: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = enabled
        return item
    }

    @objc private func uninstallContext() {
        beginUninstall(contextSelection.compactMap(app(withID:)).filter { $0.protection == nil })
    }

    @objc private func uninstallChecked() {
        beginUninstall(apps.filter { checked.contains($0.id) && $0.protection == nil })
    }

    // MARK: Uninstall

    private struct UninstallRequest: Sendable {
        let snapshot: AppSnapshot
        let leftoverPaths: Set<String>
    }

    private struct UninstallOutcome: Sendable {
        var movedIDs: [String] = []
        var freedBytes: Int64 = 0
        var skipped: [String] = []
        var failed: [(id: String, message: String)] = []
    }

    private func beginUninstall(_ chosen: [AppSnapshot]) {
        guard !chosen.isEmpty, !isBusy else { return }
        let requests = chosen.map { UninstallRequest(snapshot: $0, leftoverPaths: Set(chosenLeftovers(of: $0).map(\.path))) }

        var lines: [String] = []
        for request in requests {
            lines.append("\(request.snapshot.name) — app \(SectionStyle.bytes(request.snapshot.appBytes ?? 0))")
            for item in request.snapshot.related where request.leftoverPaths.contains(item.path) {
                lines.append("    \(item.kind.rawValue): \((item.path as NSString).abbreviatingWithTildeInPath) (\(item.bytes.map(SectionStyle.bytes) ?? "unknown size"))")
            }
        }
        let total = chosen.reduce(Int64(0)) { $0 &+ bytes(toRemove: $1) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = chosen.count == 1 ? "Uninstall “\(chosen[0].name)”?" : "Uninstall \(chosen.count.formatted()) apps?"
        var shown = Array(lines.prefix(15))
        if lines.count > 15 { shown.append("and \((lines.count - 15).formatted()) more") }
        var info = shown.joined(separator: "\n") + "\n\nTotal size: \(SectionStyle.bytes(total))."
        info += "\nEverything goes to the Trash, where you can restore it from Finder. Space is freed when you empty the Trash."
        info += "\nApps that are running will be skipped. Each app is rechecked first, and apps that changed since the scan are skipped too."
        let hidden = chosen.filter { app in !visible.contains { apps[$0].id == app.id } }.count
        if hidden > 0 { info += "\n\n\(hidden.formatted()) of these apps are hidden by the current search or exclusions." }
        alert.informativeText = info
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        let running = Self.runningBundleIDs()
        statusLabel.stringValue = "Rechecking \(chosen.count.formatted()) app\(chosen.count == 1 ? "" : "s") before moving them to the Trash…"
        actionTask = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Self.performUninstall(requests, running: running)
            await self?.finishUninstall(outcome)
        }
        resultsBrowser.reloadData()
        updateSummary()
        updateDetail()
        SectionEvents.post()
    }

    /// Rescans just these bundle identifiers, matches each chosen app to the fresh result by bundle
    /// identifier and location, and uninstalls only those that still match, are not protected or
    /// running, and have not changed version.
    nonisolated private static func performUninstall(_ requests: [UninstallRequest], running: Set<String>) -> UninstallOutcome {
        var outcome = UninstallOutcome()
        let fresh: [InstalledApp]
        do {
            fresh = try AppInventory.scan(onlyBundleIDs: Set(requests.map(\.snapshot.bundleID)), runningBundleIDs: running, isCancelled: { false })
        } catch {
            outcome.skipped = requests.map { "\($0.snapshot.name) (could not recheck: \(error.localizedDescription))" }
            return outcome
        }
        let resolution = AppInventory.resolve(requests.map(\.snapshot), against: fresh)
        outcome.skipped = resolution.skipped.map { "\($0.snapshot.name) (\($0.reason))" }
        for (snapshot, app) in resolution.matched {
            guard let request = requests.first(where: { $0.snapshot.id == snapshot.id }) else { continue }
            let leftovers = app.related.filter { request.leftoverPaths.contains($0.url.path) }
            do {
                try AppInventory.uninstall(app, leftovers: leftovers, isRunning: { running.contains($0) })
                outcome.movedIDs.append(snapshot.id)
                outcome.freedBytes = outcome.freedBytes &+ leftovers.reduce(app.appBytes ?? 0) { $0 &+ ($1.bytes ?? 0) }
            } catch {
                outcome.failed.append((snapshot.id, "\(snapshot.name): \(error.localizedDescription)"))
            }
        }
        return outcome
    }

    private func finishUninstall(_ outcome: UninstallOutcome) {
        actionTask = nil
        let moved = Set(outcome.movedIDs)
        apps.removeAll { moved.contains($0.id) }
        checked.subtract(moved)
        for id in moved { leftoverChoice[id] = nil }
        // A failed app may already have lost some leftovers; drop the ones that are gone.
        for (id, _) in outcome.failed {
            if let index = apps.firstIndex(where: { $0.id == id }) {
                apps[index].related = apps[index].related.filter { FileManager.default.fileExists(atPath: $0.path) }
            }
        }
        var text = "Moved \(moved.count.formatted()) app\(moved.count == 1 ? "" : "s") (\(SectionStyle.bytes(outcome.freedBytes))) to the Trash."
        if !outcome.skipped.isEmpty {
            text += " Skipped \(outcome.skipped.count.formatted()): " + outcome.skipped.prefix(3).joined(separator: "; ") + (outcome.skipped.count > 3 ? "; …" : ".")
        }
        if !outcome.failed.isEmpty {
            text += " Failed \(outcome.failed.count.formatted()): " + outcome.failed.prefix(3).map(\.message).joined(separator: "; ") + (outcome.failed.count > 3 ? "; …" : ".")
        }
        statusLabel.stringValue = text
        saveSnapshot()
        refilter()
        SectionEvents.post()
    }

    // MARK: Clear cache

    @objc private func clearCache() {
        guard !isBusy, let id = contextID, let app = app(withID: id), app.protection == nil, let cache = app.cache else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear the cache of “\(app.name)”?"
        alert.informativeText = "\((cache.path as NSString).abbreviatingWithTildeInPath)\n\n\(cache.bytes.map(SectionStyle.bytes) ?? "Unknown size"). "
            + "The cache folder goes to the Trash, where you can restore it from Finder. The app rebuilds it when needed. "
            + "The app is rechecked first and skipped if it is running or changed since the scan."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        let running = Self.runningBundleIDs()
        statusLabel.stringValue = "Rechecking \(app.name) before clearing its cache…"
        let freed = cache.bytes ?? 0
        actionTask = Task.detached(priority: .userInitiated) { [weak self] in
            let message = Self.performClearCache(app, running: running)
            await self?.finishClearCache(id: app.id, name: app.name, freed: freed, failure: message)
        }
        resultsBrowser.reloadData()
        updateSummary()
        SectionEvents.post()
    }

    /// Returns nil on success, otherwise why nothing was moved.
    nonisolated private static func performClearCache(_ snapshot: AppSnapshot, running: Set<String>) -> String? {
        do {
            let fresh = try AppInventory.scan(onlyBundleIDs: [snapshot.bundleID], runningBundleIDs: running, isCancelled: { false })
            guard let app = AppInventory.resolve([snapshot], against: fresh).matched.first?.fresh else {
                let reason = AppInventory.resolve([snapshot], against: fresh).skipped.first?.reason ?? "changed since the scan"
                return "\(snapshot.name) skipped: \(reason)."
            }
            try AppInventory.moveCacheToTrash(app, isRunning: { running.contains($0) })
            return nil
        } catch {
            return "\(snapshot.name): \(error.localizedDescription)"
        }
    }

    private func finishClearCache(id: String, name: String, freed: Int64, failure: String?) {
        actionTask = nil
        if let failure {
            statusLabel.stringValue = "Cache not cleared. " + failure
        } else {
            if let index = apps.firstIndex(where: { $0.id == id }) { apps[index].related.removeAll { $0.kind == .cache } }
            statusLabel.stringValue = "Moved the cache of \(name) (\(SectionStyle.bytes(freed))) to the Trash."
            saveSnapshot()
        }
        refilter()
        SectionEvents.post()
    }
}

/// An application row: icon, name, and version with bundle identifier.
private final class AppCellView: NSTableCellView {
    private let nameField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let iconView = NSImageView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        nameField.font = .systemFont(ofSize: 13, weight: .medium)
        nameField.lineBreakMode = .byTruncatingTail
        detailField.font = .systemFont(ofSize: 11)
        detailField.textColor = .secondaryLabelColor
        detailField.lineBreakMode = .byTruncatingTail
        iconView.imageScaling = .scaleProportionallyUpOrDown
        let texts = NSStackView(views: [nameField, detailField])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        iconView.translatesAutoresizingMaskIntoConstraints = false
        texts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        addSubview(texts)
        imageView = iconView
        textField = nameField
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),
            texts.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            texts.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func configure(icon: NSImage, name: String, detail: String) {
        iconView.image = icon
        nameField.stringValue = name
        detailField.stringValue = detail
    }
}
