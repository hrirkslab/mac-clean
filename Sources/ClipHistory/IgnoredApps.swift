import Foundation

/// Bundle identifiers of apps whose copies are never stored (password managers by default).
enum IgnoredApps {
    private static let defaultsKey = "ignoredBundleIDs"
    private static let defaults = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password",
        "com.agilebits.onepassword7", "com.bitwarden.desktop",
    ]

    static var bundleIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: defaultsKey) ?? defaults }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    static func add(_ bundleID: String) {
        guard !bundleIDs.contains(bundleID) else { return }
        bundleIDs.append(bundleID)
    }
}
