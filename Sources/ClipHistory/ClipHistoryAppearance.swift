import AppKit

enum ClipHistoryAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor
    func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
func makeClipHistoryGlassBackground() -> NSView? {
    guard #available(macOS 26.0, *) else { return nil }
    let view = NSGlassEffectView()
    view.style = .clear
    view.contentView = NSView()
    view.cornerRadius = 14
    view.translatesAutoresizingMaskIntoConstraints = false
    return view
}
