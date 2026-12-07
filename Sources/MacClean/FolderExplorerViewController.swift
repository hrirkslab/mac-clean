import AppKit
import Foundation
import MacCleanCore

@MainActor
final class FolderExplorerViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate, ResultsBrowserDelegate {
    private enum ListMode: Int { case folders, largeFiles }

    private static let resultLimit = 200
    private let fixedFolder: URL?
    private let chooseButton = NSButton(title: "Choose Folder…", target: nil, action: nil)
    private let revealButton = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let modeControl = NSSegmentedControl(labels: ["Top-level items", "Large files"], trackingMode: .selectOne, target: nil, action: nil)
    private let resultsBrowser = ResultsBrowser()
    private var tableView: NSTableView { resultsBrowser.tableView }
    private var search = ""
    private var lastFolder: URL?
    private let statusLabel = NSTextField(labelWithString: "Choose a folder to review its storage.")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "No folder selected")
    private var result: ScanResult?
    private var visibleEntries: [StorageEntry] = []
    private var mode: ListMode = .folders
    private(set) var sortOrder: SortOrder? = SortOrder(key: .size, ascending: false)
    var sortKeys: [(SortKey, String)] { [(.size, "Size"), (.date, "Date Modified"), (.name, "Name"), (.kind, "Kind")] }

    func applySort(_ order: SortOrder) {
        sortOrder = order
        refreshEntries()
    }
    private var scanTask: Task<Void, Never>?

    var browser: ResultsBrowser? { resultsBrowser }
    private let analysis = AnalysisNote()
    private lazy var trashButton = TrashFlow.button(target: self, action: #selector(trashSelected))
    private var showsSavedResults = false

    /// What was on screen before a scan began, so a cancelled or failed scan can put it back.
    private struct Shown {
        let folder: URL?
        let result: ScanResult?
        let savedAt: Date?
        let wasSaved: Bool
    }
    private var previous: Shown?
    /// The trash message to keep in the status line while and after the automatic refresh.
    private var pendingOutcome: String?

    var scanTitle: String {
        if fixedFolder != nil { return analysis.savedAt == nil ? "Scan Downloads" : "Refresh Downloads" }
        if lastFolder == nil { return "Choose Folder…" }
        return analysis.savedAt == nil ? "Rescan Folder" : "Refresh Folder"
    }
    var canScan: Bool { scanTask == nil }
    var canCancel: Bool { scanTask != nil && scanTask?.isCancelled == false }

    /// With `fixedFolder` the page always scans that folder (the Downloads page).
    init(fixedFolder: URL?) {
        self.fixedFolder = fixedFolder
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

    private func cacheKey(for folder: URL) -> String {
        fixedFolder != nil ? ScanCache.Key.downloads : ScanCache.key(forFolder: folder)
    }

    /// Shows the folder's last scan without scanning again. The Downloads page always uses its own
    /// folder; the Folder Explorer reopens the folder it last scanned. Rows whose files are gone are
    /// dropped and the totals are lowered to match.
    private func restoreSavedResults() {
        let folder: URL
        if let fixedFolder {
            folder = fixedFolder
        } else if let last = ScanCache.shared.load(LastExplorerFolder.self, key: ScanCache.Key.lastExplorerFolder) {
            folder = URL(fileURLWithPath: last.value.path, isDirectory: true)
        } else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let cached = ScanCache.shared.load(ScanResult.self, key: cacheKey(for: folder)),
              cached.value.folder.standardizedFileURL.path == folder.standardizedFileURL.path else { return }
        let (adjusted, dropped) = cached.value.removingMissing()
        lastFolder = folder
        result = adjusted
        pathLabel.stringValue = (folder.path as NSString).abbreviatingWithTildeInPath
        resultsBrowser.emptyMessage = "No items found."
        showsSavedResults = true
        analysis.set(cached.savedAt)
        refreshEntries()
        showSummary(adjusted, dropped: dropped)
        SectionEvents.post()
    }

    private func showSummary(_ value: ScanResult, dropped: Int = 0) {
        var text = "\(Self.byteString(value.logicalBytes)) logical size · \(value.fileCount.formatted()) files · \(value.skippedCount.formatted()) skipped"
        if dropped > 0 { text += " · totals adjusted for \(dropped.formatted()) item\(dropped == 1 ? "" : "s") that no longer exist" }
        summaryLabel.stringValue = text
    }

    func forgetCachedResults() {
        guard showsSavedResults, scanTask == nil else { return }
        showsSavedResults = false
        result = nil
        if fixedFolder == nil {
            lastFolder = nil
            pathLabel.stringValue = "No folder selected"
        }
        analysis.set(nil)
        summaryLabel.stringValue = ""
        resultsBrowser.emptyMessage = fixedFolder != nil
            ? "Choose Scan Downloads in the toolbar to review this folder."
            : "Choose a folder to review its storage."
        refreshEntries()
        statusLabel.stringValue = fixedFolder != nil ? "Choose Scan Downloads in the toolbar." : "Choose a folder to review its storage."
        SectionEvents.post()
    }

    func performScan() {
        if let fixedFolder { scanFolder(fixedFolder) }
        else if let lastFolder { startScan(lastFolder) }
        else { chooseFolder() }
    }

    func performCancel() { cancelScan() }

    func applySearch(_ text: String) {
        search = text
        refreshEntries()
    }

    @objc private func exclusionsChanged() { refreshEntries() }

    private func buildInterface() {
        chooseButton.bezelStyle = .push
        chooseButton.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        chooseButton.imagePosition = .imageLeading
        chooseButton.target = self
        chooseButton.action = #selector(chooseFolder)
        chooseButton.isHidden = fixedFolder != nil
        revealButton.bezelStyle = .push
        revealButton.target = self
        revealButton.action = #selector(revealSelection)
        revealButton.isEnabled = false

        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(changeResultMode)

        let title = fixedFolder != nil
            ? SectionStyle.header("Downloads", subtitle: "The largest items and files in your Downloads folder. Scans are read-only.")
            : SectionStyle.header("Folder explorer", subtitle: "Scan any folder for its largest immediate items or largest files anywhere inside it.")
        if let fixedFolder { pathLabel.stringValue = (fixedFolder.path as NSString).abbreviatingWithTildeInPath }
        pathLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        pathLabel.textColor = .secondaryLabelColor
        SectionStyle.status(statusLabel)
        SectionStyle.secondary(summaryLabel)
        pathLabel.lineBreakMode = .byTruncatingMiddle

        tableView.allowsColumnReordering = false
        tableView.rowHeight = 30
        tableView.dataSource = self
        tableView.delegate = self
        addColumn("name", title: "Item", width: 470)
        addColumn("size", title: "Logical size", width: 130)
        addColumn("modified", title: "Modified", width: 180)
        resultsBrowser.delegate = self
        resultsBrowser.emptyMessage = fixedFolder != nil
            ? "Choose Scan Downloads in the toolbar to review this folder."
            : "Choose a folder to review its storage."
        let tableScroll = Glass.contentSurface(resultsBrowser)

        let folderIcon = NSImageView(image: NSImage(systemSymbolName: fixedFolder != nil ? "arrow.down.circle.fill" : "folder.fill", accessibilityDescription: nil) ?? NSImage())
        folderIcon.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        folderIcon.contentTintColor = .controlAccentColor
        let listControls = NSStackView(views: [folderIcon, pathLabel, NSView(), chooseButton, modeControl])
        listControls.orientation = .horizontal
        listControls.alignment = .centerY
        listControls.spacing = 10
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let controlsPanel = Glass.panel(listControls, cornerRadius: 14, padding: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 10))
        let footer = NSStackView(views: [statusLabel, NSView(), SelectionSummaryLabel(browser: resultsBrowser), trashButton, revealButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        let root = NSStackView(views: [title, controlsPanel, tableScroll, footer, summaryLabel, analysis.label])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            title.widthAnchor.constraint(equalTo: root.widthAnchor),
            tableScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
            controlsPanel.widthAnchor.constraint(equalTo: root.widthAnchor),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor),
            summaryLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            analysis.label.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        // Let the table take all flexible vertical space in the window.
        tableScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    private func addColumn(_ identifier: String, title: String, width: CGFloat) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.title = title
        column.width = width
        column.minWidth = identifier == "name" ? 220 : 110
        tableView.addTableColumn(column)
    }

    @objc func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to scan"
        panel.prompt = "Scan Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startScan(url)
    }

    private func scanFolder(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            statusLabel.stringValue = "\(url.lastPathComponent) folder was not found."
            return
        }
        startScan(url)
    }

    func startScan(_ folder: URL) {
        guard scanTask == nil else { return }
        _ = view
        previous = Shown(folder: lastFolder, result: result, savedAt: analysis.savedAt, wasSaved: showsSavedResults)
        let sameFolder = result != nil && lastFolder?.standardizedFileURL.path == folder.standardizedFileURL.path
        lastFolder = folder
        pathLabel.stringValue = (folder.path as NSString).abbreviatingWithTildeInPath
        if sameFolder {
            // A refresh keeps the rows on screen until the new results replace them.
            statusLabel.stringValue = "Recalculating…"
        } else {
            result = nil
            visibleEntries = []
            tableView.reloadData()
            analysis.set(nil)
            summaryLabel.stringValue = ""
            statusLabel.stringValue = "Scanning…"
            resultsBrowser.emptyMessage = "Scanning…"
        }
        chooseButton.isEnabled = false
        revealButton.isEnabled = false

        let resultLimit = Self.resultLimit
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let scanResult: Result<ScanResult, Error>
            do {
                let value = try StorageScanner.scan(folder: folder, resultLimit: resultLimit, isCancelled: { Task.isCancelled })
                scanResult = .success(value)
            } catch {
                scanResult = .failure(error)
            }
            await self?.finishScan(scanResult)
        }
        SectionEvents.post()
    }

    private func finishScan(_ scanResult: Result<ScanResult, Error>) {
        let wasCancelled = scanTask?.isCancelled == true
        scanTask = nil
        let outcome = pendingOutcome
        pendingOutcome = nil
        chooseButton.isEnabled = true
        resultsBrowser.emptyMessage = "No items found."
        SectionEvents.post()
        if wasCancelled {
            restorePrevious()
            statusLabel.stringValue = outcome.map { TrashFlow.finalStatus($0, .cancelled) }
                ?? "Scan cancelled." + (analysis.savedAt == nil ? "" : " Showing the previous results.")
            return
        }
        switch scanResult {
        case .success(let value):
            let savedAt = Date()
            result = value
            showsSavedResults = false
            analysis.set(savedAt)
            refreshEntries()
            showSummary(value)
            if let folder = lastFolder {
                ScanCache.shared.saveInBackground(value, key: cacheKey(for: folder), savedAt: savedAt)
                if fixedFolder == nil {
                    ScanCache.shared.saveInBackground(LastExplorerFolder(path: folder.standardizedFileURL.path),
                                                      key: ScanCache.Key.lastExplorerFolder, savedAt: savedAt)
                }
            }
            if let outcome { statusLabel.stringValue = TrashFlow.finalStatus(outcome, .refreshed) }
            SectionEvents.post()
        case .failure(let error):
            restorePrevious()
            statusLabel.stringValue = outcome.map { TrashFlow.finalStatus($0, .failed) }
                ?? "Scan failed. \(error.localizedDescription)" + (analysis.savedAt == nil ? "" : " Showing the previous results.")
        }
    }

    /// Puts back what was shown before the scan began (a cancelled or failed scan changes nothing).
    private func restorePrevious() {
        guard let before = previous else { return }
        previous = nil
        lastFolder = before.folder
        result = before.result
        showsSavedResults = before.wasSaved
        pathLabel.stringValue = before.folder.map { ($0.path as NSString).abbreviatingWithTildeInPath }
            ?? (fixedFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "No folder selected")
        analysis.set(before.savedAt)
        if let restored = before.result {
            showSummary(restored)
        } else {
            summaryLabel.stringValue = ""
        }
        refreshEntries()
        SectionEvents.post()
    }

    @objc private func cancelScan() {
        scanTask?.cancel()
        statusLabel.stringValue = "Cancelling scan…"
        SectionEvents.post()
    }

    @objc private func changeResultMode() {
        mode = modeControl.selectedSegment == 1 ? .largeFiles : .folders
        refreshEntries()
    }


    private func refreshEntries() {
        guard isViewLoaded else { return }
        tableView.deselectAll(nil)
        guard let result else {
            visibleEntries = []
            resultsBrowser.reloadData()
            return
        }
        let exclusions = ExclusionStore.shared
        let source = (mode == .largeFiles ? result.largeFiles : result.entries).filter {
            !exclusions.excludes($0.url) && ResultSearch.matches(search, [$0.url.lastPathComponent, $0.url.path])
        }
        let order = sortOrder ?? SortOrder(key: .size, ascending: false)
        visibleEntries = source.sorted { left, right in
            switch order.key {
            case .size: if let result = order.compare(left.logicalBytes, right.logicalBytes) { return result }
            case .date: if let result = order.compare(left.modifiedAt, right.modifiedAt) { return result }
            case .kind:
                let a = left.isDirectory ? "" : left.url.pathExtension.lowercased()
                let b = right.isDirectory ? "" : right.url.pathExtension.lowercased()
                if a != b { return order.compareNames(a, b) }
            case .name: break
            }
            return order.compareNames(left.url.lastPathComponent, right.url.lastPathComponent)
        }
        resultsBrowser.reloadData()
        let noun = mode == .largeFiles ? "file" : "item"
        let count = visibleEntries.count
        if count == 0 {
            statusLabel.stringValue = "No \(noun)s found."
        } else if count == Self.resultLimit {
            statusLabel.stringValue = "Showing the \(count.formatted()) largest \(noun)s."
        } else {
            let unit = count == 1 ? noun : noun + "s"
            statusLabel.stringValue = "Showing \(count.formatted()) \(unit)."
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleEntries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleEntries.indices.contains(row), let identifier = tableColumn?.identifier else { return nil }
        let entry = visibleEntries[row]
        let cell = tableView.reusableLabelCell(identifier, owner: self)
        cell.textField?.font = identifier.rawValue == "name" ? .systemFont(ofSize: 13) : .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        switch identifier.rawValue {
        case "name":
            cell.textField?.stringValue = relativeName(entry)
            cell.toolTip = entry.url.path
        case "size": cell.textField?.stringValue = Self.byteString(entry.logicalBytes)
        case "modified": cell.textField?.stringValue = entry.modifiedAt.map(Self.dateString) ?? "—"
        default: break
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        revealButton.isEnabled = tableView.selectedRow >= 0
        trashButton.isEnabled = scanTask == nil && resultsBrowser.canTrashSelection
    }

    // MARK: Move to Trash

    var supportsMultiTrash: Bool { true }

    @objc private func trashSelected() { resultsBrowser.trashSelection() }

    func trashAvailability(in browser: ResultsBrowser, at index: Int) -> TrashAvailability {
        guard scanTask == nil else { return .unavailable("A scan is running.") }
        guard visibleEntries.indices.contains(index) else { return .unavailable("Nothing to move.") }
        return TrashFlow.availability(for: visibleEntries[index].url)
    }

    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash indexes: IndexSet) {
        guard scanTask == nil else { return }
        let rows = indexes.filter { visibleEntries.indices.contains($0) }.map {
            TrashRow(url: visibleEntries[$0].url, bytes: visibleEntries[$0].logicalBytes)
        }
        TrashFlow.perform(rows) { [weak self] outcome, message in self?.didTrash(outcome, message) }
    }

    /// Drops what is gone, lowers the totals, and saves the snapshot (with its own time) so trashed rows do not return.
    private func didTrash(_ outcome: TrashPolicy.Report, _ message: String) {
        if !outcome.trashed.isEmpty, let current = result {
            let (adjusted, dropped) = current.removingMissing()
            result = adjusted
            refreshEntries()
            showSummary(adjusted, dropped: dropped)
            if let folder = lastFolder {
                ScanCache.shared.saveInBackground(adjusted, key: cacheKey(for: folder), savedAt: analysis.savedAt ?? Date())
            }
        }
        statusLabel.stringValue = message
        trashButton.isEnabled = scanTask == nil && resultsBrowser.canTrashSelection
        guard !outcome.trashed.isEmpty else { return }
        TrashFlow.announceMoved(from: self)
        // Rescan the same folder (no chooser) so sizes and totals match the disk. A running scan is left alone.
        guard scanTask == nil, let folder = fixedFolder ?? lastFolder else { return }
        pendingOutcome = message
        startScan(folder)
        if scanTask != nil { statusLabel.stringValue = TrashFlow.refreshingStatus(message) } else { pendingOutcome = nil }
    }

    private func relativeName(_ entry: StorageEntry) -> String {
        let folderPath = result?.folder.path ?? ""
        let pathPrefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
        let path = entry.url.standardizedFileURL.path
        return path.hasPrefix(pathPrefix) ? String(path.dropFirst(pathPrefix.count)) : path
    }

    // MARK: Results browser

    func resultCount(in browser: ResultsBrowser) -> Int { visibleEntries.count }

    func resultItem(in browser: ResultsBrowser, at index: Int) -> ResultItem {
        let entry = visibleEntries[index]
        let modified = entry.modifiedAt.map(Self.dateString) ?? "—"
        return ResultItem(title: entry.url.lastPathComponent, subtitle: modified,
                          detail: Self.byteString(entry.logicalBytes), url: entry.url, bytes: entry.logicalBytes)
    }

    func resultsBrowser(_ browser: ResultsBrowser, activate index: Int) {
        guard visibleEntries.indices.contains(index) else { return }
        let entry = visibleEntries[index]
        if entry.isDirectory, fixedFolder == nil, scanTask == nil { startScan(entry.url) }
        else { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
    }

    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem] {
        guard visibleEntries.indices.contains(index), visibleEntries[index].isDirectory, fixedFolder == nil else { return [] }
        let item = NSMenuItem(title: "Scan This Folder", action: #selector(scanSelectedFolder), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        item.isEnabled = scanTask == nil
        return [item]
    }

    @objc private func scanSelectedFolder() {
        let row = tableView.selectedRow
        guard visibleEntries.indices.contains(row), visibleEntries[row].isDirectory else { return }
        startScan(visibleEntries[row].url)
    }

    @objc private func revealSelection() {
        let row = tableView.selectedRow
        guard visibleEntries.indices.contains(row) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([visibleEntries[row].url])
    }

    private static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func dateString(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
