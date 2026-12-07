import AppKit
import ClipboardCore

extension Notification.Name {
    /// Posted whenever the stored history changes (new copy, delete, pin, clear, use).
    static let clipHistoryDidChange = Notification.Name("ClipHistoryDidChange")
}

/// Polls the general pasteboard and stores every new copy.
@MainActor
final class PasteboardMonitor {
    private let store: ClipStore
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var timer: Timer?

    init(store: ClipStore) {
        self.store = store
    }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Lets macOS batch this wake-up with other work instead of waking the CPU on its own.
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Call right after writing to the pasteboard ourselves so that write is not captured as a new copy.
    func ignoreCurrentChange() {
        lastChangeCount = NSPasteboard.general.changeCount
    }

    /// Puts a history item back on the pasteboard without re-capturing it, and records the use of the original.
    /// With `plainText`, only the plain text is written (images and files fall back to the full item).
    func copy(_ item: ClipItem, plainText: Bool = false) {
        (plainText ? item.snapshot.plainText ?? item.snapshot : item.snapshot).write(to: .general)
        ignoreCurrentChange()
        do {
            try store.markUsed(id: item.id)
        } catch {
            NSLog("ClipHistory: could not mark item used: \(error)")
        }
        NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
    }

    /// Honor explicit attribution when present. The foreground app is an estimate for copies without a source marker.
    private static func sourceBundleID(of pasteboard: NSPasteboard, frontmost: NSRunningApplication?) -> String? {
        let marker = pasteboard.string(forType: NSPasteboard.PasteboardType("org.nspasteboard.source"))
        if let marker, marker.utf8.count <= 255, !marker.isEmpty,
           marker.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) {
            return marker
        }
        return frontmost?.bundleIdentifier
    }

    private func poll() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        let frontmost = NSWorkspace.shared.frontmostApplication
        let bundleID = Self.sourceBundleID(of: pasteboard, frontmost: frontmost)
        if let bundleID, IgnoredApps.bundleIDs.contains(bundleID) { return }
        guard let snapshot = PasteboardSnapshot.capture(from: pasteboard),
              pasteboard.changeCount == count else { return }
        let source = bundleID.map { ClipSource.capture(bundleIdentifier: $0, frontmost: frontmost) }
        do {
            try store.save(snapshot, source: source)
        } catch {
            NSLog("ClipHistory: could not save clipboard item: \(error)")
        }
        NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
    }
}
