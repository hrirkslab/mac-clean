import AppKit
import UniformTypeIdentifiers

/// "Ignored Apps" window: apps whose clipboard copies are never saved.
@MainActor
final class IgnoredAppsWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("IgnoredApp")

    private let table = NSTableView()
    private let removeButton = NSButton(title: "–", target: nil, action: nil)

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.title = "Ignored Apps"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent(in: window)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func present() {
        table.reloadData()
        updateRemoveButton()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { IgnoredApps.bundleIDs.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: nil) as? NSTableCellView ?? makeCell()
        let bundleID = IgnoredApps.bundleIDs[row]
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            cell.imageView?.image = NSWorkspace.shared.icon(forFile: url.path)
            cell.textField?.stringValue = FileManager.default.displayName(atPath: url.path)
        } else {
            cell.imageView?.image = nil
            cell.textField?.stringValue = bundleID
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateRemoveButton()
    }

    private func makeCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.cellIdentifier
        let icon = NSImageView()
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        cell.imageView = icon
        cell.textField = label
        for view in [icon, label] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    // MARK: Actions

    @objc private func addApp() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
                NSLog("ClipHistory: \(url.path) has no bundle identifier")
                return
            }
            IgnoredApps.add(bundleID)
            self?.table.reloadData()
        }
    }

    @objc private func removeSelected() {
        let row = table.selectedRow
        var ids = IgnoredApps.bundleIDs
        guard ids.indices.contains(row) else { return }
        ids.remove(at: row)
        IgnoredApps.bundleIDs = ids
        table.reloadData()
        updateRemoveButton()
    }

    private func updateRemoveButton() {
        removeButton.isEnabled = table.selectedRow >= 0
    }

    // MARK: Setup

    private func buildContent(in window: NSWindow) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 32
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let addButton = NSButton(title: "+", target: self, action: #selector(addApp))
        removeButton.target = self
        removeButton.action = #selector(removeSelected)
        let note = NSTextField(wrappingLabelWithString: "Anything copied from these apps is not saved to the history.")
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 11)

        let root = NSView()
        for view in [scroll, addButton, removeButton, note] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        window.contentView = root
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            addButton.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            addButton.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            removeButton.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 4),
            removeButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            note.topAnchor.constraint(equalTo: addButton.bottomAnchor, constant: 8),
            note.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            note.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
    }
}
