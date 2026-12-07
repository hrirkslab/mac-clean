import AppKit
import MacCleanCore

/// Lists paths hidden from results and lets the person show them again.
@MainActor
final class ExclusionsViewController: NSViewController, SectionPage, NSTableViewDataSource, NSTableViewDelegate {
    private let tableView = NSTableView()
    private let addButton = NSButton(title: "Add…", target: nil, action: nil)
    private let removeButton = NSButton(title: "Show in Results Again", target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    private let selectionLabel = NSTextField(labelWithString: "Nothing selected")
    private var search = ""
    private var visible: [String] = []

    var scanTitle: String { "Scan" }
    var canScan: Bool { false }
    func performScan() {}

    var canBulkSelect: Bool { !visible.isEmpty }

    func applyBulk(_ operation: BulkSelection) {
        let all = IndexSet(0..<visible.count)
        switch operation {
        case .all: tableView.selectRowIndexes(all, byExtendingSelection: false)
        case .none: tableView.deselectAll(nil)
        case .invert: tableView.selectRowIndexes(all.subtracting(tableView.selectedRowIndexes), byExtendingSelection: false)
        }
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: ExclusionStore.didChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = NSView()
        let header = SectionStyle.header("Exclusions", subtitle: "Paths you excluded are hidden from every results list, including everything inside them. Scans, totals and cleanup safety checks are unchanged.")
        addButton.bezelStyle = .push
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addButton.imagePosition = .imageLeading
        addButton.target = self
        addButton.action = #selector(addExclusion)
        removeButton.bezelStyle = .push
        removeButton.image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)
        removeButton.imagePosition = .imageLeading
        removeButton.target = self
        removeButton.action = #selector(removeSelected)
        SectionStyle.secondary(countLabel)
        SectionStyle.secondary(selectionLabel)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        column.title = "Excluded path"
        tableView.addTableColumn(column)
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.rowHeight = 28
        tableView.allowsMultipleSelection = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        let menu = NSMenu()
        let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(revealClicked), keyEquivalent: "")
        reveal.target = self
        let remove = NSMenuItem(title: "Show in Results Again", action: #selector(removeSelected), keyEquivalent: "")
        remove.target = self
        menu.items = [reveal, .separator(), remove]
        tableView.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let surface = Glass.contentSurface(scroll)

        let bar = NSStackView(views: [addButton, removeButton, NSView(), selectionLabel, countLabel])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 8
        let barPanel = Glass.panel(bar, cornerRadius: 14, padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 12))
        let root = NSStackView(views: [header, barPanel, surface])
        SectionStyle.install(root, in: view)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            barPanel.widthAnchor.constraint(equalTo: root.widthAnchor),
            surface.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        surface.setContentHuggingPriority(.defaultLow, for: .vertical)
        reload()
    }

    func applySearch(_ text: String) {
        search = text
        reload()
    }

    @objc private func reload() {
        let paths = ExclusionStore.shared.exclusions.paths
        visible = paths.filter { ResultSearch.matches(search, [$0]) }
        guard isViewLoaded else { return }
        tableView.reloadData()
        countLabel.stringValue = paths.isEmpty
            ? "Nothing excluded. Right-click a result and choose Exclude from Results."
            : "\(paths.count.formatted()) of \(ResultExclusions.limit.formatted()) excluded"
        updateButtons()
    }

    private func updateButtons() {
        let count = tableView.selectedRowIndexes.count
        removeButton.isEnabled = count > 0
        selectionLabel.stringValue = count > 0 ? "\(count.formatted()) selected" : "Nothing selected"
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, visible.indices.contains(row) else { return nil }
        let cell = tableView.reusableLabelCell(id, owner: self)
        cell.textField?.stringValue = (visible[row] as NSString).abbreviatingWithTildeInPath
        cell.toolTip = visible[row]
        return cell
    }

    @objc private func addExclusion() {
        let panel = NSOpenPanel()
        panel.title = "Choose items to hide from results"
        panel.prompt = "Exclude"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach { ExclusionStore.shared.add($0) }
    }

    @objc private func removeSelected() {
        var rows = tableView.selectedRowIndexes
        if tableView.clickedRow >= 0, !rows.contains(tableView.clickedRow) { rows = IndexSet(integer: tableView.clickedRow) }
        let paths = rows.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
        paths.forEach { ExclusionStore.shared.remove($0) }
    }

    @objc private func revealClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard visible.indices.contains(row) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: visible[row])])
    }
}
