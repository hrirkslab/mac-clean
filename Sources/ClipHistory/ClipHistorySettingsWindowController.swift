import AppKit
import Carbon.HIToolbox

@MainActor
private final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class ClipHistorySettingsWindowController: NSWindowController, NSWindowDelegate {
    var applyShortcuts: (ShortcutSettings) -> String? = { _ in nil }
    var applyRetentionDays: (Int?) -> Void = { _ in }
    var setLaunchAtLogin: (Bool) -> String? = { _ in nil }
    var readLaunchAtLogin: () -> (enabled: Bool, status: String?) = { (false, nil) }
    var recordingChanged: (Bool) -> Void = { _ in }
    var applyAppearance: (ClipHistoryAppearance) -> Void = { _ in }
    var applyLiquidGlass: (Bool) -> Void = { _ in }

    private var shortcuts = ShortcutSettings.defaults
    private var retentionDays: Int?
    private var loginEnabled = false
    private var loginStatus: String?
    private var shortcutStatus: String?
    private var recordingAction: ShortcutAction?
    private var eventMonitor: Any?
    private var appearance: ClipHistoryAppearance = .system
    private var liquidGlass = false

    private let shortcutRows = NSStackView()
    private let shortcutMessage = NSTextField(wrappingLabelWithString: "")
    private let loginCheckbox = NSButton(checkboxWithTitle: "Launch Clip History at login", target: nil, action: nil)
    private let loginMessage = NSTextField(wrappingLabelWithString: "")
    private let retentionPopup = NSPopUpButton()
    private let appearanceControl = NSSegmentedControl(labels: ClipHistoryAppearance.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let liquidGlassCheckbox = NSButton(checkboxWithTitle: "Use Liquid Glass", target: nil, action: nil)

    init() {
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 568),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Clip History Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildInterface()
    }

    required init?(coder: NSCoder) { nil }

    func present(shortcuts: ShortcutSettings, retentionDays: Int?, loginEnabled: Bool,
                 loginStatus: String?, shortcutStatus: String?,
                 appearance: ClipHistoryAppearance = .system, liquidGlass: Bool = false) {
        self.shortcuts = shortcuts
        self.retentionDays = retentionDays
        self.loginEnabled = loginEnabled
        self.loginStatus = loginStatus
        self.shortcutStatus = shortcutStatus
        self.appearance = appearance
        self.liquidGlass = liquidGlass
        refreshControls()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        finishRecording()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard recordingAction != nil else { return }
        finishRecording()
        shortcutStatus = nil
        refreshControls()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        let current = readLaunchAtLogin()
        loginEnabled = current.enabled
        loginStatus = current.status
        refreshControls()
    }

    private func buildInterface() {
        guard let window, let content = window.contentView else { return }
        let loginGroup = group(title: "Startup")
        loginCheckbox.target = self
        loginCheckbox.action = #selector(loginChanged(_:))
        loginCheckbox.setAccessibilityLabel("Launch Clip History at login")
        styleMessage(loginMessage)
        loginGroup.addArrangedSubview(loginCheckbox)
        loginGroup.addArrangedSubview(loginMessage)

        let appearanceGroup = group(title: "Appearance")
        appearanceControl.selectedSegment = ClipHistoryAppearance.allCases.firstIndex(of: appearance) ?? 0
        appearanceControl.target = self
        appearanceControl.action = #selector(appearanceChanged(_:))
        appearanceControl.setAccessibilityLabel("Appearance")
        appearanceControl.setAccessibilityIdentifier("appearance")
        appearanceGroup.addArrangedSubview(appearanceControl)
        if #available(macOS 26, *) {
            liquidGlassCheckbox.state = liquidGlass ? .on : .off
            liquidGlassCheckbox.target = self
            liquidGlassCheckbox.action = #selector(liquidGlassChanged(_:))
            liquidGlassCheckbox.setAccessibilityLabel("Use Liquid Glass")
            liquidGlassCheckbox.setAccessibilityIdentifier("liquidGlass")
            liquidGlassCheckbox.toolTip = "Apply Liquid Glass to the search and action controls in Clipboard Explorer."
            appearanceGroup.addArrangedSubview(liquidGlassCheckbox)
        }

        let retentionGroup = group(title: "History")
        let retentionRow = NSStackView()
        retentionRow.orientation = .horizontal
        retentionRow.alignment = .centerY
        retentionRow.spacing = 12
        let retentionLabel = NSTextField(labelWithString: "Keep unused items for")
        retentionPopup.addItems(withTitles: ["7 days", "15 days", "30 days", "90 days", "No time limit"])
        for (index, days) in [7, 15, 30, 90, -1].enumerated() { retentionPopup.item(at: index)?.tag = days }
        retentionPopup.target = self
        retentionPopup.action = #selector(retentionChanged(_:))
        retentionPopup.setAccessibilityLabel("Time limit for unused clipboard items")
        retentionPopup.setAccessibilityIdentifier("retention")
        retentionRow.addArrangedSubview(retentionLabel)
        retentionRow.addArrangedSubview(retentionPopup)
        retentionRow.addArrangedSubview(NSView())
        retentionGroup.addArrangedSubview(retentionRow)
        let retentionHint = NSTextField(wrappingLabelWithString: "Expiration runs at launch and hourly. Pinned items are kept. History size limits still apply.")
        retentionHint.textColor = .secondaryLabelColor
        retentionHint.font = .systemFont(ofSize: 11)
        retentionGroup.addArrangedSubview(retentionHint)

        let shortcutGroup = group(title: "Keyboard Shortcuts")
        shortcutRows.orientation = .vertical
        shortcutRows.alignment = .leading
        shortcutRows.spacing = 8
        for action in ShortcutAction.allCases {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 12
            let label = NSTextField(labelWithString: action.title)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.setAccessibilityLabel("\(action.title) shortcut")
            let recorder = NSButton(title: "", target: self, action: #selector(recordShortcut(_:)))
            recorder.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
            recorder.bezelStyle = .rounded
            recorder.setButtonType(.momentaryPushIn)
            recorder.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
            recorder.setAccessibilityLabel("Record \(action.title) shortcut")
            recorder.setAccessibilityHelp("Press to record a keyboard shortcut. Press Escape to cancel recording.")
            row.addArrangedSubview(label)
            row.addArrangedSubview(NSView())
            row.addArrangedSubview(recorder)
            shortcutRows.addArrangedSubview(row)
        }
        styleMessage(shortcutMessage)
        shortcutGroup.addArrangedSubview(shortcutRows)
        shortcutGroup.addArrangedSubview(shortcutMessage)
        let reset = NSButton(title: "Reset Shortcuts", target: self, action: #selector(resetShortcuts))
        reset.bezelStyle = .rounded
        reset.setAccessibilityHelp("Restore all Clip History shortcut defaults.")
        shortcutGroup.addArrangedSubview(reset)

        let firstSeparator = NSBox()
        let secondSeparator = NSBox()
        let thirdSeparator = NSBox()
        firstSeparator.boxType = .separator
        secondSeparator.boxType = .separator
        thirdSeparator.boxType = .separator
        let stack = NSStackView(views: [loginGroup, firstSeparator, appearanceGroup, secondSeparator, retentionGroup, thirdSeparator, shortcutGroup])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        for section in [loginGroup, firstSeparator, appearanceGroup, secondSeparator, retentionGroup, thirdSeparator, shortcutGroup] {
            section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            shortcutRows.widthAnchor.constraint(equalTo: shortcutGroup.widthAnchor),
            retentionHint.widthAnchor.constraint(equalTo: retentionGroup.widthAnchor),
            loginMessage.widthAnchor.constraint(equalTo: loginGroup.widthAnchor),
            shortcutMessage.widthAnchor.constraint(equalTo: shortcutGroup.widthAnchor),
        ])
        for row in shortcutRows.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: shortcutRows.widthAnchor).isActive = true
        }
        window.center()
    }

    private func group(title: String) -> NSStackView {
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let stack = NSStackView(views: [heading])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        return stack
    }

    private func styleMessage(_ field: NSTextField) {
        field.font = .systemFont(ofSize: 11)
        field.textColor = .secondaryLabelColor
        field.isHidden = true
        field.setAccessibilityElement(true)
        field.setAccessibilityRole(.staticText)
    }

    private func refreshControls() {
        appearanceControl.selectedSegment = ClipHistoryAppearance.allCases.firstIndex(of: appearance) ?? 0
        if #available(macOS 26, *) {
            liquidGlassCheckbox.state = liquidGlass ? .on : .off
        }
        for row in shortcutRows.arrangedSubviews {
            guard let button = (row as? NSStackView)?.views.last as? NSButton,
                  let action = button.identifier.flatMap({ ShortcutAction(rawValue: $0.rawValue) }) else { continue }
            button.title = recordingAction == action ? "Type a shortcut… (Esc to cancel)" : shortcuts[action].title
            button.setAccessibilityLabel(recordingAction == action
                                         ? "Recording \(action.title) shortcut. Press Escape to cancel."
                                         : "\(action.title) shortcut: \(shortcuts[action].title). Activate to record a new shortcut.")
        }
        if let status = shortcutStatus {
            shortcutMessage.stringValue = status
            shortcutMessage.textColor = .systemRed
            shortcutMessage.isHidden = false
        } else {
            shortcutMessage.stringValue = recordingAction.map { "Press a shortcut for \($0.title). Escape cancels." } ?? ""
            shortcutMessage.textColor = .secondaryLabelColor
            shortcutMessage.isHidden = shortcutMessage.stringValue.isEmpty
        }
        loginCheckbox.state = loginEnabled ? .on : .off
        loginMessage.stringValue = loginStatus ?? ""
        loginMessage.textColor = loginStatus == nil ? .secondaryLabelColor : .systemRed
        loginMessage.isHidden = loginStatus == nil
        retentionPopup.selectItem(withTag: retentionDays ?? -1)
    }

    @objc private func recordShortcut(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let action = ShortcutAction(rawValue: raw) else { return }
        if recordingAction == action {
            finishRecording()
            shortcutStatus = nil
            refreshControls()
            return
        }
        finishRecording()
        recordingAction = action
        shortcutStatus = nil
        recordingChanged(true)
        installKeyMonitor()
        refreshControls()
    }

    private func installKeyMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, let action = self.recordingAction else { return event }
            if event.keyCode == kVK_Escape {
                self.finishRecording()
                self.shortcutStatus = nil
                self.refreshControls()
                return nil
            }
            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "w" { return event }
            guard let binding = ShortcutBinding(event: event, for: action) else {
                self.shortcutStatus = action == .pinUnpin
                    ? "Use a letter with Command, or a letter or number with Control, Command+Shift, or Command+Option. Some shortcuts are reserved."
                    : "Use a letter or number with Control, Command+Shift, or Command+Option. Some shortcuts are reserved."
                self.refreshControls()
                return nil
            }
            self.finishRecording()
            var proposed = self.shortcuts
            proposed[action] = binding
            if let error = self.applyShortcuts(proposed) {
                self.shortcutStatus = error
            } else {
                self.shortcuts = proposed
                self.shortcutStatus = nil
            }
            self.refreshControls()
            return nil
        }
    }

    private func finishRecording() {
        guard recordingAction != nil else { return }
        recordingAction = nil
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
        recordingChanged(false)
    }

    @objc private func resetShortcuts() {
        finishRecording()
        let defaults = ShortcutSettings.defaults
        if let error = applyShortcuts(defaults) { shortcutStatus = error }
        else { shortcuts = defaults; shortcutStatus = nil }
        refreshControls()
    }

    @objc private func retentionChanged(_ sender: NSPopUpButton) {
        let tag = sender.selectedTag()
        retentionDays = tag == -1 ? nil : tag
        applyRetentionDays(retentionDays)
    }

    @objc private func appearanceChanged(_ sender: NSSegmentedControl) {
        guard ClipHistoryAppearance.allCases.indices.contains(sender.selectedSegment) else { return }
        appearance = ClipHistoryAppearance.allCases[sender.selectedSegment]
        applyAppearance(appearance)
    }

    @objc private func liquidGlassChanged(_ sender: NSButton) {
        guard #available(macOS 26, *) else { return }
        liquidGlass = sender.state == .on
        applyLiquidGlass(liquidGlass)
    }

    @objc private func loginChanged(_ sender: NSButton) {
        let proposed = sender.state == .on
        let error = setLaunchAtLogin(proposed)
        let current = readLaunchAtLogin()
        loginEnabled = current.enabled
        loginStatus = error ?? current.status
        refreshControls()
    }
}
