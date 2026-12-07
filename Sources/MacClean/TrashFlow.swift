import AppKit
import Foundation
import MacCleanCore

/// One row offered for "Move to Trash…": where it is and what it is worth.
struct TrashRow {
    let url: URL
    let bytes: Int64?
}

/// The shared "Move to Trash…" flow for pages that trash plain files and folders: policy check,
/// confirmation, then `TrashPolicy.moveToTrash` (recheck, then `FileManager.trashItem`), off the
/// main thread. Junk Caches and Developer build outputs keep their own flows.
@MainActor
enum TrashFlow {
    static func availability(for url: URL?) -> TrashAvailability {
        guard let url else { return .unavailable("This row is not a file or folder.") }
        if let reason = TrashPolicy.refusalReason(url: url) { return .unavailable(reason) }
        return .available
    }

    /// Confirms, then moves the allowed rows. `done` runs on the main actor with the outcome; it is
    /// not called when the user cancels.
    static func perform(_ rows: [TrashRow], done: @escaping @MainActor @Sendable (TrashPolicy.Report, String) -> Void) {
        let allowed = rows.filter { TrashPolicy.isAllowed(url: $0.url) }
        let top = Set(TrashPolicy.topLevel(allowed.map(\.url)).map { $0.path })
        let counted = allowed.filter { top.contains($0.url.path) }
        guard !counted.isEmpty else { return }
        let known = counted.compactMap(\.bytes).reduce(Int64(0), &+)
        let size = ByteCountFormatter.string(fromByteCount: known, countStyle: .file)
        let partial = counted.contains { $0.bytes == nil }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = counted.count == 1 ? "Move “\(counted[0].url.lastPathComponent)” to Trash?"
            : "Move \(counted.count.formatted()) items to Trash?"
        var lines = counted.prefix(15).map { ($0.url.path as NSString).abbreviatingWithTildeInPath }
        if counted.count > 15 { lines.append("and \((counted.count - 15).formatted()) more") }
        var info = lines.joined(separator: "\n") + "\n\nTotal size: \(partial ? "at least " : "")\(size)."
        info += "\nThey go to the Trash, where you can restore them from Finder. Space is freed when you empty the Trash."
        if allowed.count < rows.count { info += "\n\n\(rows.count - allowed.count) selected item(s) cannot be moved here and are left alone." }
        alert.informativeText = info
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        let urls = counted.map(\.url)
        Task.detached(priority: .userInitiated) {
            let report = TrashPolicy.moveToTrash(urls)
            let moved = Set(report.trashed.map { $0.path })
            let freed = counted.filter { moved.contains($0.url.path) }.compactMap(\.bytes).reduce(Int64(0), &+)
            var message = "Moved \(report.trashed.count.formatted()) item\(report.trashed.count == 1 ? "" : "s") (\(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))) to the Trash."
            let problems = report.skipped + report.failures
            if !problems.isEmpty {
                message += " \(problems.count.formatted()) not moved: " + problems.prefix(3).joined(separator: "; ") + (problems.count > 3 ? "; …" : "")
            }
            await done(report, message)
        }
    }

    /// Posted (object: the page that did it) after a page moved at least one item to the Trash, so
    /// other pages can mark their numbers as possibly changed. It never starts a scan by itself.
    static let didMoveItems = Notification.Name("MacCleanDidMoveItemsToTrash")

    static func announceMoved(from page: AnyObject) {
        NotificationCenter.default.post(name: didMoveItems, object: page)
        SectionEvents.post()
    }

    /// How the automatic refresh after a move ended; shapes the status line that keeps the move's message.
    enum RefreshEnd { case refreshed, cancelled, failed }

    static func refreshingStatus(_ message: String) -> String { message + " · Refreshing…" }

    static func finalStatus(_ message: String, _ end: RefreshEnd) -> String {
        switch end {
        case .refreshed: message + " · refreshed"
        case .cancelled: message + " · refresh cancelled; the list may be out of date"
        case .failed: message + " · refresh failed; the list may be out of date"
        }
    }

    static func button(target: AnyObject, action: Selector) -> NSButton {
        let button = SectionStyle.button("Move to Trash…", symbol: "trash", target: target, action: action)
        button.hasDestructiveAction = true
        button.isEnabled = false
        button.toolTip = "Move the selected items to the Trash (⌘⌫). You can restore them from there."
        return button
    }

    /// True when `url` is `trashed` or lies inside it.
    static func isCovered(_ url: URL, by trashed: [URL]) -> Bool {
        let path = url.path
        return trashed.contains { path == $0.path || path.hasPrefix($0.path + "/") }
    }
}
