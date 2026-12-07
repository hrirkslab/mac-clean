import AppKit
import ClipboardCore

extension ClipSource {
    @MainActor private static let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    @MainActor var appIcon: NSImage? {
        let key = bundleIdentifier as NSString
        if let icon = Self.iconCache.object(forKey: key) { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        Self.iconCache.setObject(icon, forKey: key)
        return icon
    }

    @MainActor static func capture(bundleIdentifier: String, frontmost: NSRunningApplication?) -> Self {
        if frontmost?.bundleIdentifier == bundleIdentifier, let name = frontmost?.localizedName {
            return Self(bundleIdentifier: bundleIdentifier, name: name)
        }
        if let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first?.localizedName {
            return Self(bundleIdentifier: bundleIdentifier, name: name)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            let bundle = Bundle(url: url)
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            return Self(bundleIdentifier: bundleIdentifier, name: name)
        }
        return Self(bundleIdentifier: bundleIdentifier, name: bundleIdentifier)
    }
}
