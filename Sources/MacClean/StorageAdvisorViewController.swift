import AppKit
import MacCleanCore

@MainActor
final class StorageAdvisorViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate, ResultsBrowserDelegate {
    private enum Section: Int {
        case archive, keepLocal, developer, applications

        var kind: StorageAdviceItem.Kind {
            switch self {
            case .archive: .archive
            case .keepLocal: .keepLocal
            case .developer: .developer
            case .applications: .application
            }
        }

        var scope: String {
            switch self {
            case .archive: "Large older files worth reviewing. You decide what to archive."
            case .keepLocal: "Recent activity suggests keeping these files on this Mac."
            case .developer: "Build outputs worth reviewing. Keep the source and Git metadata."
            case .applications: "Running apps appear first, followed by apps with a Spotlight last-opened date."
            }
        }
    }

    private let navigate: (AppSection) -> Void
    private let mode = NSSegmentedControl(labels: ["Large & Old Files", "Keep Local", "Developer", "Applications"], trackingMode: .selectOne, target: nil, action: nil)
    private let inspectButton = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let archiveButton = NSButton(title: "Archive Selected…", target: nil, action: nil)
    private let chooseButton = NSButton(title: "Archive Another File…", target: nil, action: nil)
    private let cleanupButton = NSButton(title: "Review Caches", target: nil, action: nil)
    private let finishButton = NSButton(title: "Review Verified Copy…", target: nil, action: nil)
    private let buildButton = NSButton(title: "Review Build Output…", target: nil, action: nil)
    private let resultsBrowser = ResultsBrowser()
    private var table: NSTableView { resultsBrowser.tableView }
    private var search = ""
    private let scopeLabel = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "Scan to find large files, build outputs, and application activity.")
    private var section = Section.archive
    private var items: [StorageAdviceItem] = []
    private var visible: [StorageAdviceItem] = []
    private var receipt: ArchiveReceipt?
    private var task: Task<Void, Never>?
    private var canCancelTask = false
    private let analysis = AnalysisNote()
    private lazy var trashButton = TrashFlow.button(target: self, action: #selector(trashSelected))
    private var showsSavedResults = false
    /// The move message to keep in the status line while and after the automatic refresh.
    private var pendingOutcome: String?

    var browser: ResultsBrowser? { resultsBrowser }
    var scanTitle: String { analysis.savedAt == nil ? "Scan for Advice" : "Refresh Advice" }
    var canScan: Bool { task == nil }
    var canCancel: Bool { canCancelTask }
    var sortKeys: [(SortKey, String)] { [(.kind, "Suggested Order"), (.size, "Size"), (.name, "Name")] }
    private(set) var sortOrder: SortOrder? = SortOrder(key: .kind, ascending: true)

    func applySort(_ order: SortOrder) {
        sortOrder = order
        refreshSection()
    }

    init(navigate: @escaping (AppSection) -> Void) {
        self.navigate = navigate
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshSectionFromExclusions), name: ExclusionStore.didChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = NSView()
        buildInterface()
        refreshSection()
        restoreSavedResults()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        analysis.refresh()
    }

    func performScan() { scan() }
    func performCancel() { cancel() }

    func applySearch(_ text: String) {
        search = text
        refreshSection()
    }

    @objc private func refreshSectionFromExclusions() { refreshSection() }

    private func buildInterface() {
        let header = SectionStyle.header("Storage advisor", subtitle: "Large older files, build outputs and app activity, read from file metadata. You decide what to archive or remove.")
        mode.segmentStyle = .automatic
        mode.selectedSegment = section.rawValue
        mode.target = self
        mode.action = #selector(changeSection)

        configure(inspectButton, #selector(reveal))
        configure(archiveButton, #selector(archiveSelected))
        configure(chooseButton, #selector(chooseSource))
        configure(cleanupButton, #selector(reviewCaches))
        configure(finishButton, #selector(reviewCopy))
        configure(buildButton, #selector(reviewBuildOutput))

        cleanupButton.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        cleanupButton.imagePosition = .imageLeading
        let modeRow = makeRow([mode, NSView(), cleanupButton])
        let modePanel = Glass.panel(modeRow, cornerRadius: 14, padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        let archiveControls = makeRow([inspectButton, trashButton, NSView(), SelectionSummaryLabel(browser: resultsBrowser), buildButton, archiveButton, chooseButton, finishButton])

        table.rowHeight = 36
        table.dataSource = self
        table.delegate = self
        addColumn("item", title: "Location", width: 330)
        addColumn("size", title: "Allocated", width: 105)
        addColumn("detail", title: "Why it appears", width: 380)
        resultsBrowser.delegate = self
        resultsBrowser.emptyMessage = "Choose Scan for Advice in the toolbar."
        let scroll = Glass.contentSurface(resultsBrowser)
        status.font = .systemFont(ofSize: 12.5, weight: .medium)
        SectionStyle.secondary(scopeLabel)

        let root = NSStackView(views: [header, modePanel, scroll, scopeLabel, archiveControls, status, analysis.label])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            modePanel.widthAnchor.constraint(equalTo: root.widthAnchor),
            archiveControls.widthAnchor.constraint(equalTo: root.widthAnchor),
            scopeLabel.widthAnchor.constraint(equalTo: root.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170),
            status.widthAnchor.constraint(equalTo: root.widthAnchor),
            analysis.label.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    private func configure(_ button: NSButton, _ action: Selector) {
        button.bezelStyle = .push
        button.target = self
        button.action = action
    }

    private func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func addColumn(_ identifier: String, title: String, width: CGFloat) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.title = title
        column.width = width
        table.addTableColumn(column)
    }

    @objc private func scan() {
        guard task == nil else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
        status.stringValue = "Reading file, project, and application metadata…"
        canCancelTask = true
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try StorageAdvice.scan(runningApplications: running, isCancelled: { Task.isCancelled }) }
            await self?.finishScan(result)
        }
        updateControls()
    }

    /// After something was moved to the Trash (or the original after an archive), rescans so sizes and
    /// the saved snapshot match the disk, keeping `message` in the status line. Does nothing while a task runs.
    private func refreshAfterMove(_ message: String) {
        TrashFlow.announceMoved(from: self)
        guard task == nil else { return }
        pendingOutcome = message
        scan()
        if task != nil { status.stringValue = TrashFlow.refreshingStatus(message) } else { pendingOutcome = nil }
    }

    private func finishScan(_ result: Result<[StorageAdviceItem], Error>) {
        task = nil
        canCancelTask = false
        let outcome = pendingOutcome
        pendingOutcome = nil
        switch result {
        case .success(let advice):
            let savedAt = Date()
            items = advice
            status.stringValue = "\(advice.count.formatted()) items found. Choose a view to review them."
            showsSavedResults = false
            analysis.set(savedAt)
            ScanCache.shared.saveInBackground(advice, key: ScanCache.Key.advice, savedAt: savedAt)
            if let outcome { status.stringValue = TrashFlow.finalStatus(outcome, .refreshed) }
        case .failure(let error):
            // The previous snapshot, if any, stays on screen.
            if let outcome {
                status.stringValue = TrashFlow.finalStatus(outcome, error is CancellationError ? .cancelled : .failed)
            } else {
                status.stringValue = (error is CancellationError ? "Scan cancelled." : error.localizedDescription)
                    + (analysis.savedAt == nil ? "" : " Showing the previous results.")
            }
        }
        refreshSection()
    }

    /// Shows the last scan without scanning again. Rows whose files are gone are dropped.
    private func restoreSavedResults() {
        guard let cached = ScanCache.shared.load([StorageAdviceItem].self, key: ScanCache.Key.advice) else { return }
        items = cached.value.removingMissing()
        status.stringValue = "\(items.count.formatted()) saved items. Choose a view to review them."
        showsSavedResults = true
        analysis.set(cached.savedAt)
        refreshSection()
    }

    func forgetCachedResults() {
        guard showsSavedResults, task == nil else { return }
        showsSavedResults = false
        items = []
        analysis.set(nil)
        status.stringValue = "Scan to find large files, build outputs, and application activity."
        refreshSection()
    }

    @objc private func changeSection() {
        section = Section(rawValue: mode.selectedSegment) ?? .archive
        refreshSection()
    }

    private func refreshSection() {
        let exclusions = ExclusionStore.shared
        visible = items.filter {
            $0.kind == section.kind && !exclusions.excludes($0.url) && ResultSearch.matches(search, [$0.url.path, $0.detail])
        }
        if let order = sortOrder, order.key != .kind {
            visible.sort { a, b in
                if order.key == .size, let result = order.compare(a.allocatedBytes, b.allocatedBytes) { return result }
                return order.compareNames(a.url.lastPathComponent, b.url.lastPathComponent)
            }
        } else if sortOrder?.ascending == false {
            visible.reverse()
        }
        guard isViewLoaded else { return }
        scopeLabel.stringValue = visible.isEmpty && !items.isEmpty ? section.scope + " No matching items." : section.scope
        table.deselectAll(nil)
        resultsBrowser.emptyMessage = items.isEmpty ? "Choose Scan for Advice in the toolbar." : "No matching items."
        resultsBrowser.reloadData()
        updateControls()
    }

    @objc private func cancel() {
        guard canCancelTask else { return }
        task?.cancel()
        canCancelTask = false
        status.stringValue = "Cancelling…"
        updateControls()
    }

    private var selected: StorageAdviceItem? {
        let row = table.selectedRow
        return visible.indices.contains(row) ? visible[row] : nil
    }

    @objc private func reveal() {
        if let item = selected {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
    }

    @objc private func reviewCaches() { navigate(.junk) }

    @objc private func reviewBuildOutput() {
        guard task == nil, let item = selected, item.isBuildOutput else { return }
        status.stringValue = "Checking Git and measuring the build output…"
        canCancelTask = true
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try CacheCleanup.previewBuildOutput(item.url, isCancelled: { Task.isCancelled }) }
            await self?.showBuildPreview(result)
        }
        updateControls()
    }

    private func showBuildPreview(_ result: Result<CacheCandidate, Error>) {
        let cancelled = task?.isCancelled == true
        task = nil
        canCancelTask = false
        updateControls()
        guard !cancelled else { status.stringValue = "Build review cancelled."; return }
        let candidate: CacheCandidate
        switch result {
        case .failure(let error):
            status.stringValue = error.localizedDescription
            return
        case .success(let value):
            candidate = value
        }
        let bytes = ByteCountFormatter.string(fromByteCount: candidate.allocatedBytes, countStyle: .file)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move this build output to Trash?"
        alert.informativeText = "\(candidate.url.path)\n\nEstimated allocated size: \(bytes). \(candidate.detail) Stop builds that are using this folder before continuing."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else {
            status.stringValue = "Build output kept."
            return
        }
        status.stringValue = "Rechecking and moving the build output…"
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try CacheCleanup.moveToTrash(candidate) }
            await self?.finishBuildMove(result, candidate: candidate)
        }
        updateControls()
    }

    private func finishBuildMove(_ result: Result<Void, Error>, candidate: CacheCandidate) {
        task = nil
        switch result {
        case .success:
            items.removeAll { $0.url.path == candidate.url.path }
            ScanCache.shared.saveInBackground(items, key: ScanCache.Key.advice, savedAt: analysis.savedAt ?? Date())
            let message = "Build output moved to Trash. Space is freed when Trash is emptied."
            status.stringValue = message
            refreshSection()
            refreshAfterMove(message)
        case .failure(let error):
            status.stringValue = error.localizedDescription
            updateControls()
        }
    }

    @objc private func archiveSelected() {
        guard task == nil, receipt == nil, section == .archive, let item = selected else { return }
        // The row may come from a saved scan: make sure the file is still there before asking where to copy it.
        guard FileManager.default.fileExists(atPath: item.url.path) else {
            items.removeAll { $0.url.path == item.url.path }
            status.stringValue = "\(item.url.lastPathComponent) no longer exists. Refresh to update the list."
            refreshSection()
            return
        }
        chooseDestination(for: item.url)
    }

    @objc private func chooseSource() {
        guard task == nil, receipt == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a file to archive"
        panel.prompt = "Choose File"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        if panel.runModal() == .OK, let file = panel.url {
            chooseDestination(for: file)
        }
    }

    private func chooseDestination(for source: URL) {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder on a mounted network drive"
        panel.prompt = "Choose Destination"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        guard NetworkArchive.canArchive(to: directory) else {
            status.stringValue = "Choose an existing folder on a mounted network drive."
            return
        }

        let alert = NSAlert()
        alert.messageText = "Copy this file to the network drive?"
        alert.informativeText = "\(source.path)\n\nDestination folder: \(directory.path)\n\nThe share’s permissions control access to the copy. The original stays on this Mac during verification."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Copy and Verify")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        status.stringValue = "Copying and verifying \(source.lastPathComponent)…"
        canCancelTask = true
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try NetworkArchive.copy(source: source, to: directory, isCancelled: { Task.isCancelled }) }
            await self?.finishCopy(result)
        }
        updateControls()
    }

    private func finishCopy(_ result: Result<ArchiveReceipt, Error>) {
        task = nil
        canCancelTask = false
        switch result {
        case .success(let verified):
            receipt = verified
            status.stringValue = "Verified copy at \(verified.destination.path). The original is still on this Mac."
        case .failure(let error):
            status.stringValue = error is CancellationError ? "Archive cancelled. The original is still on this Mac." : error.localizedDescription
        }
        updateControls()
    }

    @objc private func reviewCopy() {
        guard task == nil, let current = receipt else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Review the verified archive"
        let retention = current.canMoveOriginalToTrash
            ? "Moving the original to Trash frees space after Trash is emptied."
            : "The original will stay because the export is tracked in Git or Git could not verify it."
        alert.informativeText = "Original: \(current.source.path)\n\nVerified copy: \(current.destination.path)\n\n\(retention)"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Keep Both Copies")
        if current.canMoveOriginalToTrash {
            alert.addButton(withTitle: "Move Original to Trash").hasDestructiveAction = true
        }
        switch alert.runModal() {
        case .alertSecondButtonReturn:
            receipt = nil
            status.stringValue = "Both copies were kept."
            updateControls()
        case .alertThirdButtonReturn:
            status.stringValue = "Rechecking both copies before moving the original…"
            task = Task.detached(priority: .userInitiated) { [weak self] in
                let result = Result { try NetworkArchive.moveSourceToTrash(after: current) }
                await self?.finishMove(result, archive: current)
            }
            updateControls()
        default:
            break
        }
    }

    private func finishMove(_ result: Result<Void, Error>, archive: ArchiveReceipt) {
        task = nil
        switch result {
        case .success:
            receipt = nil
            items.removeAll { $0.url.path == archive.source.path }
            ScanCache.shared.saveInBackground(items, key: ScanCache.Key.advice, savedAt: analysis.savedAt ?? Date())
            let message = "Original moved to Trash. Archive kept at \(archive.destination.path)."
            status.stringValue = message
            refreshSection()
            refreshAfterMove(message)
        case .failure(let error):
            status.stringValue = error.localizedDescription
            updateControls()
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }

    private func updateControls() {
        let ready = task == nil
        SectionEvents.post()
        inspectButton.isEnabled = selected != nil
        trashButton.isEnabled = ready && resultsBrowser.canTrashSelection
        trashButton.isHidden = section == .applications
        buildButton.isHidden = section != .developer
        buildButton.isEnabled = ready && selected?.isBuildOutput == true
        archiveButton.isHidden = section != .archive
        archiveButton.isEnabled = ready && section == .archive && selected != nil && receipt == nil
        chooseButton.isHidden = section != .archive
        chooseButton.isEnabled = ready && receipt == nil
        finishButton.isHidden = receipt == nil
        finishButton.isEnabled = ready && receipt != nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard visible.indices.contains(row), let identifier = column?.identifier else { return nil }
        let advice = visible[row]
        let cell = tableView.reusableLabelCell(identifier, owner: self)
        guard let label = cell.textField else { return nil }
        let id = identifier.rawValue
        label.lineBreakMode = id == "item" ? .byTruncatingMiddle : .byTruncatingTail
        label.font = id == "size" ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 13)
        switch id {
        case "item":
            label.stringValue = (advice.url.path as NSString).abbreviatingWithTildeInPath
            cell.toolTip = advice.url.path
        case "size":
            label.stringValue = advice.allocatedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
        case "detail":
            label.stringValue = advice.detail
            cell.toolTip = advice.detail
        default:
            break
        }
        return cell
    }

    // MARK: Results browser

    func resultCount(in browser: ResultsBrowser) -> Int { visible.count }

    func resultItem(in browser: ResultsBrowser, at index: Int) -> ResultItem {
        let advice = visible[index]
        return ResultItem(title: advice.url.lastPathComponent,
                          subtitle: (advice.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath,
                          detail: advice.allocatedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—",
                          url: advice.url, badge: advice.detail, bytes: advice.allocatedBytes)
    }

    func resultsBrowser(_ browser: ResultsBrowser, activate index: Int) { reveal() }

    var supportsMultiTrash: Bool { true }

    @objc private func trashSelected() { resultsBrowser.trashSelection() }

    /// Archive and Keep Local files go through the shared Trash flow. Build outputs keep their own
    /// review (Git check, size preview, recheck) and are moved one at a time. Apps and tool caches
    /// are not offered.
    func trashAvailability(in browser: ResultsBrowser, at index: Int) -> TrashAvailability {
        guard task == nil else { return .unavailable("Another task is running.") }
        guard visible.indices.contains(index) else { return .unavailable("Nothing to move.") }
        let item = visible[index]
        switch item.kind {
        case .application: return .unavailable("Applications are not moved to Trash from here.")
        case .developer:
            guard item.isBuildOutput else { return .unavailable("Only build outputs can be moved to Trash from the Developer view.") }
            return table.selectedRowIndexes.count > 1
                ? .unavailable("Build outputs are reviewed one at a time. Select a single build output.") : .available
        case .archive, .keepLocal: return TrashFlow.availability(for: item.url)
        }
    }

    func resultsBrowser(_ browser: ResultsBrowser, moveToTrash indexes: IndexSet) {
        guard task == nil else { return }
        let chosen = indexes.filter { visible.indices.contains($0) }.map { visible[$0] }
        if chosen.count == 1, chosen[0].isBuildOutput {
            reviewBuildOutput()   // Git check, size preview, confirmation, recheck
            return
        }
        let rows = chosen.filter { $0.kind == .archive || $0.kind == .keepLocal }
            .map { TrashRow(url: $0.url, bytes: $0.allocatedBytes) }
        TrashFlow.perform(rows) { [weak self] outcome, message in self?.didTrash(outcome, message) }
    }

    /// Drops trashed rows and saves the list (with its own time) so they do not return.
    private func didTrash(_ outcome: TrashPolicy.Report, _ message: String) {
        if !outcome.trashed.isEmpty {
            items.removeAll { TrashFlow.isCovered($0.url, by: outcome.trashed) }
            ScanCache.shared.saveInBackground(items, key: ScanCache.Key.advice, savedAt: analysis.savedAt ?? Date())
            refreshSection()
        }
        status.stringValue = message
        updateControls()
        if !outcome.trashed.isEmpty { refreshAfterMove(message) }
    }

    func extraMenuItems(in browser: ResultsBrowser, at index: Int) -> [NSMenuItem] {
        guard section == .archive, task == nil, receipt == nil else { return [] }
        let item = NSMenuItem(title: "Archive to Network Drive…", action: #selector(archiveSelected), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "externaldrive.badge.icloud", accessibilityDescription: nil)
        return [item]
    }
}
