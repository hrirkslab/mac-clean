import AppKit
import Foundation
import MacCleanCore

@main
struct MacCleanApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = MacCleanApplicationDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.mainMenu = MainMenu.build(delegate: delegate)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
final class MacCleanApplicationDelegate: NSObject, NSApplicationDelegate {
    private lazy var main = MainWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        main.showWindow(nil)
        main.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openSiriSettings(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Turn off Siri in System Settings"
        alert.informativeText = "Search for Siri in System Settings and turn off Ask Siri. You can also turn off Listen for and the Siri keyboard shortcut if you see those options."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let settings = URL(fileURLWithPath: "/System/Applications/System Settings.app", isDirectory: true)
        NSWorkspace.shared.openApplication(at: settings, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func showSafetyHelp(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "How Mac Clean keeps cleanup safe"
        alert.informativeText = """
        Scans are read-only and do not follow symbolic links. Nothing is removed without a confirmation.

        Only Junk Caches and Developer build outputs can be moved to Trash. Mac Clean rechecks each item right before moving it, and space is freed only when you empty Trash.

        Browser profiles, logins and site data are outside every cleanup scope. Exclusions only hide items from results.
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// The menu bar. Page actions go to the first responder (the main window controller), so
/// their titles and enabled state follow the selected page.
@MainActor
enum MainMenu {
    static let sortMenuID = NSUserInterfaceItemIdentifier("SortByMenu")

    static func build(delegate: MacCleanApplicationDelegate) -> NSMenu {
        let menu = NSMenu()
        let appName = "Mac Clean"

        let app = submenu(appName, in: menu)
        app.addItem(withTitle: "About \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        let siri = app.addItem(withTitle: "Siri Settings…", action: #selector(MacCleanApplicationDelegate.openSiriSettings(_:)), keyEquivalent: "")
        siri.target = delegate
        app.addItem(.separator())
        let services = app.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu("File", in: menu)
        item(file, "Scan", #selector(MainWindowController.scan(_:)), "r", symbol: "arrow.clockwise")
        item(file, "Cancel Scan", #selector(MainWindowController.cancelScan(_:)), ".", symbol: "stop.circle")
        file.addItem(.separator())
        item(file, "Scan Folder…", #selector(MainWindowController.chooseFolder(_:)), "o", symbol: "folder.badge.plus")
        file.addItem(.separator())
        item(file, "Reveal in Finder", #selector(MainWindowController.revealInFinder(_:)), "r", [.command, .shift], symbol: "folder")
        item(file, "Quick Look", #selector(MainWindowController.toggleQuickLook(_:)), "y", symbol: "eye")
        item(file, "Exclude from Results", #selector(MainWindowController.excludeSelection(_:)), "e", [.command, .shift], symbol: "eye.slash")
        item(file, "Move to Trash…", #selector(MainWindowController.moveSelectionToTrash(_:)), "\u{8}", symbol: "trash")
        file.addItem(.separator())
        item(file, "Forget Saved Results…", #selector(MainWindowController.forgetSavedResults(_:)), "", symbol: "clock.arrow.circlepath")
        file.addItem(.separator())
        item(file, "Close Window", #selector(NSWindow.performClose(_:)), "w")

        let edit = submenu("Edit", in: menu)
        item(edit, "Undo", Selector(("undo:")), "z")
        item(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        item(edit, "Cut", #selector(NSText.cut(_:)), "x")
        item(edit, "Copy", #selector(NSText.copy(_:)), "c")
        item(edit, "Paste", #selector(NSText.paste(_:)), "v")
        item(edit, "Select All", #selector(NSText.selectAll(_:)), "a")
        item(edit, "Select None", #selector(MainWindowController.selectNone(_:)), "a", [.command, .shift])
        item(edit, "Invert Selection", #selector(MainWindowController.invertSelection(_:)), "a", [.command, .option])
        edit.addItem(.separator())
        item(edit, "Filter Results…", #selector(MainWindowController.focusSearch(_:)), "f", symbol: "magnifyingglass")

        let view = submenu("View", in: menu)
        item(view, "as List", #selector(MainWindowController.showAsList(_:)), "1", [.command, .control], symbol: "list.bullet")
        item(view, "as Grid", #selector(MainWindowController.showAsGrid(_:)), "2", [.command, .control], symbol: "square.grid.2x2")
        view.addItem(.separator())
        let sort = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        sort.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)
        sort.submenu = NSMenu(title: "Sort By")
        sort.submenu?.identifier = MainMenu.sortMenuID
        view.addItem(sort)
        view.addItem(.separator())
        item(view, "Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control], symbol: "sidebar.left")
        item(view, "Hide Toolbar", #selector(NSWindow.toggleToolbarShown(_:)), "t", [.command, .option])
        view.addItem(.separator())
        item(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])

        let go = submenu("Go", in: menu)
        item(go, "Back", #selector(MainWindowController.goBack(_:)), "[", symbol: "chevron.left")
        item(go, "Forward", #selector(MainWindowController.goForward(_:)), "]", symbol: "chevron.right")
        for group in AppSection.groups {
            go.addItem(.separator())
            if #available(macOS 14.0, *) { go.addItem(.sectionHeader(title: group.0)) }
            for section in group.1 {
                let entry = item(go, section.title, #selector(MainWindowController.goToSection(_:)), "\(section.rawValue + 1)", symbol: section.symbol)
                entry.tag = section.rawValue
            }
        }

        let window = submenu("Window", in: menu)
        item(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        item(window, "Zoom", #selector(NSWindow.performZoom(_:)), "")
        window.addItem(.separator())
        item(window, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), "")
        NSApp.windowsMenu = window

        let help = submenu("Help", in: menu)
        let safety = item(help, "How Cleanup Stays Safe", #selector(MacCleanApplicationDelegate.showSafetyHelp(_:)), "?", symbol: "checkmark.shield")
        safety.target = delegate
        NSApp.helpMenu = help
        return menu
    }

    private static func submenu(_ title: String, in menu: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }

    @discardableResult
    private static func item(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                             _ modifiers: NSEvent.ModifierFlags = .command, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        menu.addItem(item)
        return item
    }
}
