import AppKit
import Carbon.HIToolbox

/// The previous preset preference, read when upgrading to independent shortcuts.
private enum HotKeyChoice: String {
    case ctrlV, ctrlShiftV, cmdShiftV

    var modifiers: UInt32 {
        switch self {
        case .ctrlV: UInt32(controlKey)
        case .ctrlShiftV: UInt32(controlKey | shiftKey)
        case .cmdShiftV: UInt32(cmdKey | shiftKey)
        }
    }

    static var saved: Self {
        UserDefaults.standard.string(forKey: "hotkey").flatMap(Self.init(rawValue:)) ?? .ctrlV
    }
}

/// A shortcut target that can be configured independently of the legacy preset menu.
enum ShortcutAction: String, CaseIterable {
    case history, pinned, explorer, pinUnpin

    static let globalActions: [Self] = [.history, .pinned, .explorer]

    var title: String {
        switch self {
        case .history: "Show History"
        case .pinned: "Show Pinned"
        case .explorer: "Clipboard Explorer"
        case .pinUnpin: "Pin / Unpin"
        }
    }
}

/// A Carbon key code with the modifier mask used for global hot-key registration.
struct ShortcutBinding: Codable, Equatable {
    let keyCode: Int
    let modifiers: UInt32
    let keyLabel: String

    private static let modifierNames: [(UInt32, NSEvent.ModifierFlags, String)] = [
        (UInt32(controlKey), .control, "Control"), (UInt32(optionKey), .option, "Option"),
        (UInt32(shiftKey), .shift, "Shift"), (UInt32(cmdKey), .command, "Command")
    ]

    var title: String {
        let prefix = Self.modifierNames.compactMap { modifiers & $0.0 != 0 ? $0.2 : nil }.joined(separator: "+")
        return prefix.isEmpty ? keyLabel : "\(prefix)+\(keyLabel)"
    }

    var menuModifiers: NSEvent.ModifierFlags {
        Self.modifierNames.reduce(into: NSEvent.ModifierFlags()) { flags, modifier in
            if modifiers & modifier.0 != 0 { flags.insert(modifier.1) }
        }
    }

    /// Avoid ordinary typing and leave shortcuts that are already used inside Clip History available.
    init?(event: NSEvent, for action: ShortcutAction = .history) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let isLocalCommand = action == .pinUnpin && flags == .command
        let combinesCommand = flags.contains(.command) && (flags.contains(.shift) || flags.contains(.option))
        guard isLocalCommand || flags.contains(.control) || combinesCommand else { return nil }
        let labels = [event.charactersIgnoringModifiers, event.characters(byApplyingModifiers: [])]
        guard let label = labels.compactMap({ $0 }).first(where: {
            $0.count == 1 && ($0.first?.isLetter == true || $0.first?.isNumber == true)
        }) else { return nil }
        if isLocalCommand {
            let reserved = ["a", "c", "f", "q", "v", "w", "x", "y"]
            guard label.first?.isLetter == true, !reserved.contains(label.lowercased()) else { return nil }
        }

        let key = Int(event.keyCode)
        let favoriteKeys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                            kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        if favoriteKeys.contains(key),
           flags == .control || flags == [.control, .option] || flags == [.command, .option] { return nil }
        if flags == [.command, .shift], label.lowercased() == "c" { return nil }

        let carbon = Self.modifierNames.reduce(into: UInt32(0)) { mask, modifier in
            if flags.contains(modifier.1) { mask |= modifier.0 }
        }
        let keypadPrefix = (event.modifierFlags.contains(.numericPad) ? "Keypad " : "")
        self.init(keyCode: key, modifiers: carbon, keyLabel: keypadPrefix + label.uppercased())
    }

    func matches(_ event: NSEvent) -> Bool {
        Int(event.keyCode) == keyCode
            && event.modifierFlags.intersection([.command, .control, .option, .shift]) == menuModifiers
    }
}

struct ShortcutSettings: Codable, Equatable {
    private var history: ShortcutBinding
    private var pinned: ShortcutBinding
    private var explorer: ShortcutBinding
    private var pinUnpin: ShortcutBinding?
    private static let storageKey = "shortcutSettings"

    subscript(_ action: ShortcutAction) -> ShortcutBinding {
        get {
            switch action {
            case .history: history
            case .pinned: pinned
            case .explorer: explorer
            case .pinUnpin: pinUnpin ?? Self.defaultPinUnpin
            }
        }
        set {
            switch action {
            case .history: history = newValue
            case .pinned: pinned = newValue
            case .explorer: explorer = newValue
            case .pinUnpin: pinUnpin = newValue
            }
        }
    }

    static let defaults = Self(preset: .ctrlV)

    private init(preset: HotKeyChoice) {
        let base = preset.modifiers
        history = ShortcutBinding(keyCode: kVK_ANSI_V, modifiers: base, keyLabel: "V")
        pinned = ShortcutBinding(keyCode: kVK_ANSI_V, modifiers: base | UInt32(optionKey), keyLabel: "V")
        explorer = ShortcutBinding(keyCode: kVK_ANSI_E, modifiers: base | UInt32(optionKey), keyLabel: "E")
        pinUnpin = Self.defaultPinUnpin
    }

    private static let defaultPinUnpin = ShortcutBinding(keyCode: kVK_ANSI_P, modifiers: UInt32(cmdKey), keyLabel: "P")

    static var saved: Self {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let value = try? JSONDecoder().decode(Self.self, from: data) { return value }
        return Self(preset: HotKeyChoice.saved)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

private extension ShortcutBinding {
    init(keyCode: Int, modifiers: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }
}

/// Registers one Carbon global hot key and calls `onPress` on the main actor.
/// Each instance needs its own `id`; a press of another instance's key is passed on to the next handler.
@MainActor
final class HotKey {
    private static let signature: OSType = 0x434C4950 // 'CLIP'
    private let id: UInt32
    private let onPress: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init(id: UInt32, onPress: @escaping @MainActor () -> Void) {
        self.id = id
        self.onPress = onPress
    }

    @discardableResult
    func register(keyCode: Int, modifiers: UInt32) -> Bool {
        unregister()
        guard installHandlerIfNeeded() else { return false }
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(UInt32(keyCode), modifiers, hotKeyID, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &hotKeyRef)
        if status != noErr {
            NSLog("ClipHistory: could not register hot key \(id) (OSStatus \(status))")
            return false
        }
        return true
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    fileprivate func fire() {
        onPress()
    }

    private func installHandlerIfNeeded() -> Bool {
        guard handlerRef == nil else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var pressed = EventHotKeyID()
                let read = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                             nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
                guard read == noErr, pressed.signature == HotKey.signature,
                      MainActor.assumeIsolated({ pressed.id == hotKey.id }) else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated { hotKey.fire() }
                return noErr
            },
            1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
        if status != noErr {
            NSLog("ClipHistory: could not install hot key handler (OSStatus \(status))")
            return false
        }
        return true
    }
}
