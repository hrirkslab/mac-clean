import AppKit
import ApplicationServices
import ClipboardCore

/// Puts a history item back on the pasteboard and pastes it into the app that was active before the panel opened.
@MainActor
final class Paster {
    private let monitor: PasteboardMonitor
    private var previousApp: NSRunningApplication?

    init(monitor: PasteboardMonitor) {
        self.monitor = monitor
    }

    /// Call before showing the panel.
    func rememberFrontmostApp() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApp = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? previousApp : frontmost
    }

    func paste(_ item: ClipItem, plainText: Bool = false) {
        monitor.copy(item, plainText: plainText)
        previousApp?.activate(options: [])
        guard AXIsProcessTrusted() else {
            promptForAccessibilityOnce()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            Self.postCommandV()
        }
    }

    private var didPromptForAccessibility = false

    /// Without Accessibility access the item is only placed on the clipboard; ask once per launch so pasting can work.
    private func promptForAccessibilityOnce() {
        guard !didPromptForAccessibility else { return }
        didPromptForAccessibility = true
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: keyDown)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }
}
