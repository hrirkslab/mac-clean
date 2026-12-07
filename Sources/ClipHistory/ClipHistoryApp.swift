import AppKit
import ApplicationServices
import ClipboardCore
import ServiceManagement

@main
struct ClipHistoryApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = ClipHistoryDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
final class ClipHistoryDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var store: ClipStore?
    private var monitor: PasteboardMonitor?
    private var paster: Paster?
    private var panel: HistoryPanel?
    private var explorer: ExplorerWindowController?
    private var settingsWindow: ClipHistorySettingsWindowController?
    private var ignoredApps: IgnoredAppsWindowController?
    private var statusItem: NSStatusItem?
    private var purgeTimer: Timer?
    private lazy var hotKey = HotKey(id: 1) { [weak self] in self?.showHistory() }
    private lazy var pinnedHotKey = HotKey(id: 2) { [weak self] in self?.showPinned() }
    private lazy var explorerHotKey = HotKey(id: 3) { [weak self] in self?.showExplorer() }
    private var shortcuts = ShortcutSettings.saved
    private var activeShortcuts = Set<ShortcutAction>()
    private var isRecordingShortcut = false
    private var shortcutItems: [ShortcutAction: NSMenuItem] = [:]
    private let accessibilityItem = NSMenuItem()
    private let ignoreFrontmostItem = NSMenuItem()

    func applicationDidFinishLaunching(_ notification: Notification) {
        appearance.apply()
        let store: ClipStore
        do {
            store = try ClipStore()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Clip History cannot open its database"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        self.store = store
        purge()
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.purge() }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        purgeTimer = timer

        let monitor = PasteboardMonitor(store: store)
        monitor.start()
        self.monitor = monitor
        let paster = Paster(monitor: monitor)
        self.paster = paster

        let panel = HistoryPanel()
        panel.loadItems = { query, list in
            do {
                switch list {
                case .recent: return try store.summaries(matching: query, pinnedFirst: false, limit: 25)
                case .pinned: return try store.summaries(matching: query, pinnedOnly: true)
                }
            } catch {
                NSLog("ClipHistory: could not load history: \(error)")
                return []
            }
        }
        panel.loadFavorites = {
            do {
                return try store.summaries(pinnedOnly: true, limit: 9)
            } catch {
                NSLog("ClipHistory: could not load pinned items: \(error)")
                return []
            }
        }
        panel.loadItem = { id in
            do {
                return try store.item(id: id)
            } catch {
                NSLog("ClipHistory: could not load item: \(error)")
                return nil
            }
        }
        panel.onChoose = { [weak panel] summary, plainText in
            if let item = panel?.loadItem(summary.id) { paster.paste(item, plainText: plainText) }
        }
        panel.onDelete = { item in
            do {
                try store.delete(id: item.id)
            } catch {
                NSLog("ClipHistory: could not delete item: \(error)")
            }
            NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
        }
        panel.onTogglePin = { item in
            do {
                try store.setPinned(id: item.id, !item.isPinned)
            } catch {
                NSLog("ClipHistory: could not change pin: \(error)")
            }
            NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
        }
        panel.onOpenExplorer = { [weak self] in self?.showExplorer() }
        self.panel = panel
        explorer = ExplorerWindowController(store: store, monitor: monitor)
        explorer?.onSettings = { [weak self] in self?.showSettings() }
        explorer?.useLiquidGlass = useLiquidGlass
        applyPinShortcut()
        ignoredApps = IgnoredAppsWindowController()

        buildStatusItem()
        registerShortcuts(shortcuts, for: ShortcutAction.globalActions)
        refreshShortcutMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterShortcuts(ShortcutAction.globalActions)
    }

    private func hotKey(for action: ShortcutAction) -> HotKey? {
        switch action {
        case .history: hotKey
        case .pinned: pinnedHotKey
        case .explorer: explorerHotKey
        case .pinUnpin: nil
        }
    }

    private func registerShortcuts(_ settings: ShortcutSettings, for actions: [ShortcutAction]) {
        for action in actions {
            let binding = settings[action]
            if hotKey(for: action)?.register(keyCode: binding.keyCode, modifiers: binding.modifiers) == true {
                activeShortcuts.insert(action)
            } else {
                activeShortcuts.remove(action)
            }
        }
    }

    private func unregisterShortcuts(_ actions: [ShortcutAction]) {
        for action in actions {
            hotKey(for: action)?.unregister()
            activeShortcuts.remove(action)
        }
    }

    private func applyShortcuts(_ proposed: ShortcutSettings) -> String? {
        let actions = ShortcutAction.allCases
        var seen: [ShortcutAction] = []
        for action in actions {
            let binding = proposed[action]
            if let duplicate = seen.first(where: {
                proposed[$0].keyCode == binding.keyCode && proposed[$0].modifiers == binding.modifiers
            }) {
                return "\(action.title) and \(duplicate.title) need different shortcuts."
            }
            seen.append(action)
        }

        let changed = actions.filter { proposed[$0] != shortcuts[$0] }
        let attempted = ShortcutAction.globalActions.filter {
            changed.isEmpty ? !activeShortcuts.contains($0) : changed.contains($0)
        }
        unregisterShortcuts(attempted)
        registerShortcuts(proposed, for: attempted)
        if let failed = attempted.first(where: { !activeShortcuts.contains($0) }) {
            unregisterShortcuts(attempted)
            registerShortcuts(shortcuts, for: attempted)
            refreshShortcutMenu()
            return "macOS couldn’t register \(proposed[failed].title) for \(failed.title). Choose another shortcut."
        }

        shortcuts = proposed
        proposed.save()
        applyPinShortcut()
        refreshShortcutMenu()
        return nil
    }

    private func applyPinShortcut() {
        let binding = shortcuts[.pinUnpin]
        panel?.pinShortcut = binding
        explorer?.pinShortcut = binding
    }

    private func setRecordingShortcut(_ recording: Bool) {
        guard recording != isRecordingShortcut else { return }
        isRecordingShortcut = recording
        if recording {
            unregisterShortcuts(ShortcutAction.globalActions)
        } else {
            registerShortcuts(shortcuts, for: ShortcutAction.globalActions)
            refreshShortcutMenu()
        }
    }

    // MARK: Menu

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Clip History")
        let menu = NSMenu()
        menu.delegate = self

        for (action, selector) in [(ShortcutAction.history, #selector(showHistory)),
                                   (.pinned, #selector(showPinned)),
                                   (.explorer, #selector(showExplorer))] {
            let item = menuItem(action.title, selector)
            shortcutItems[action] = item
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(menuItem("Settings…", #selector(showSettings), key: ","))

        accessibilityItem.target = self
        accessibilityItem.action = #selector(grantAccessibility)
        menu.addItem(accessibilityItem)

        menu.addItem(.separator())
        ignoreFrontmostItem.target = self
        ignoreFrontmostItem.action = #selector(ignoreFrontmostApp(_:))
        menu.addItem(ignoreFrontmostItem)
        menu.addItem(menuItem("Ignored Apps…", #selector(showIgnoredApps)))
        menu.addItem(menuItem("Clear History…", #selector(clearHistory)))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Clip History", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func refreshShortcutMenu() {
        for (action, item) in shortcutItems {
            let name = action == .explorer ? "Clipboard Explorer…" : action.title
            let binding = shortcuts[action]
            let unavailable = !activeShortcuts.contains(action)
            let status = unavailable ? " unavailable" : ""
            item.title = "\(name) (\(binding.title)\(status))"
            if unavailable, action != .history, binding.keyLabel.count == 1 {
                item.keyEquivalent = binding.keyLabel.lowercased()
                item.keyEquivalentModifierMask = binding.menuModifiers
            } else {
                item.keyEquivalent = ""
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if AXIsProcessTrusted() {
            accessibilityItem.title = "Paste Automatically: On"
            accessibilityItem.action = nil
        } else {
            accessibilityItem.title = "Grant Accessibility Access…"
            accessibilityItem.action = #selector(grantAccessibility)
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, let bundleID = frontmost.bundleIdentifier,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           !IgnoredApps.bundleIDs.contains(bundleID) {
            ignoreFrontmostItem.title = "Ignore \(frontmost.localizedName ?? bundleID)"
            ignoreFrontmostItem.representedObject = bundleID
            ignoreFrontmostItem.isHidden = false
        } else {
            ignoreFrontmostItem.isHidden = true
        }
    }

    // MARK: Actions

    @objc private func showHistory() {
        paster?.rememberFrontmostApp()
        panel?.present()
    }

    @objc private func showPinned() {
        paster?.rememberFrontmostApp()
        panel?.present(.pinned)
    }

    @objc private func showExplorer() {
        explorer?.present()
    }

    @objc private func showIgnoredApps() {
        ignoredApps?.present()
    }

    @objc private func ignoreFrontmostApp(_ sender: NSMenuItem) {
        if let bundleID = sender.representedObject as? String { IgnoredApps.add(bundleID) }
    }

    @objc private func showSettings() {
        let controller = settingsWindow ?? makeSettingsWindow()
        settingsWindow = controller
        let login = launchAtLoginState()
        let unavailable = ShortcutAction.globalActions.filter { !activeShortcuts.contains($0) }
        controller.present(shortcuts: shortcuts, retentionDays: retentionDays,
                           loginEnabled: login.enabled, loginStatus: login.status,
                           shortcutStatus: unavailable.isEmpty ? nil : "Unavailable: " + unavailable.map(\.title).joined(separator: ", "),
                           appearance: appearance, liquidGlass: useLiquidGlass)
    }

    private func makeSettingsWindow() -> ClipHistorySettingsWindowController {
        let controller = ClipHistorySettingsWindowController()
        controller.applyShortcuts = { [weak self] in self?.applyShortcuts($0) }
        controller.recordingChanged = { [weak self] in self?.setRecordingShortcut($0) }
        controller.applyRetentionDays = { [weak self] in self?.retentionDays = $0 }
        controller.setLaunchAtLogin = { [weak self] in self?.setLaunchAtLogin($0) }
        controller.readLaunchAtLogin = { [weak self] in self?.launchAtLoginState() ?? (false, nil) }
        controller.applyAppearance = { [weak self] in self?.appearance = $0 }
        controller.applyLiquidGlass = { [weak self] in self?.useLiquidGlass = $0 }
        return controller
    }

    @objc private func grantAccessibility() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func launchAtLoginState() -> (enabled: Bool, status: String?) {
        switch SMAppService.mainApp.status {
        case .enabled: return (true, nil)
        case .requiresApproval: return (true, "Allow Clip History in System Settings → General → Login Items.")
        case .notFound: return (false, "Launch at login is available when you run the Clip History app bundle.")
        default: return (false, nil)
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return "Couldn’t change launch at login. \(error.localizedDescription)"
        }
    }

    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear clipboard history?"
        alert.informativeText = "All saved clipboard items except pinned ones will be deleted. This cannot be undone."
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try store?.clearAll()
        } catch {
            NSLog("ClipHistory: could not clear history: \(error)")
        }
        NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
    }

    private var retentionDays: Int? {
        get {
            let stored = UserDefaults.standard.object(forKey: "retentionDays") as? Int
            switch stored {
            case 0: return nil
            case 7, 15, 30, 90: return stored
            default: return Int(ClipStore.retention / 86_400)
            }
        }
        set {
            UserDefaults.standard.set(newValue ?? 0, forKey: "retentionDays")
        }
    }

    private var appearance: ClipHistoryAppearance {
        get { UserDefaults.standard.string(forKey: "appearance").flatMap(ClipHistoryAppearance.init(rawValue:)) ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "appearance")
            newValue.apply()
        }
    }

    private var useLiquidGlass: Bool {
        get {
            guard #available(macOS 26.0, *) else { return false }
            return UserDefaults.standard.object(forKey: "useLiquidGlass") as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "useLiquidGlass")
            explorer?.useLiquidGlass = newValue
        }
    }

    private func purge() {
        do {
            if let store, try store.purge(olderThan: retentionDays.map { TimeInterval($0) * 86_400 }) > 0 {
                NotificationCenter.default.post(name: .clipHistoryDidChange, object: nil)
            }
        } catch {
            NSLog("ClipHistory: purge failed: \(error)")
        }
    }
}
