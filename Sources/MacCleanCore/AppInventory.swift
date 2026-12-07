import CoreServices
import Darwin
import Foundation

/// An installed application and the user data macOS keeps under its bundle identifier.
public struct InstalledApp: Sendable {
    public let name: String
    public let url: URL
    public let bundleID: String
    public let version: String?
    public let appBytes: Int64?
    public let lastUsed: Date?
    public let related: [AppRelatedItem]
    /// Why Mac Clean will not uninstall this app, if it will not.
    public let protection: String?
    fileprivate let identity: ItemIdentity

    public var cache: AppRelatedItem? { related.first { $0.kind == .cache } }
    public var relatedBytes: Int64 { related.reduce(0) { AppInventory.add($0, $1.bytes ?? 0) } }
    public var totalBytes: Int64 { AppInventory.add(appBytes ?? 0, relatedBytes) }

    public func isUnused(now: Date, days: Int) -> Bool {
        guard let lastUsed else { return true }
        return now.timeIntervalSince(lastUsed) >= TimeInterval(days) * 86_400
    }
}

public struct AppRelatedItem: Sendable {
    public enum Kind: String, Sendable, CaseIterable, Codable {
        case cache = "Cache"
        case applicationSupport = "Application Support"
        case preferences = "Preferences"
        case logs = "Logs"
        case container = "Container"
        case groupContainer = "Group Container"
        case savedState = "Saved State"
        case httpStorage = "HTTP Storage (cookies)"
        case webKit = "WebKit Data"

        /// Data a person may want to keep even after removing the app.
        public var holdsUserData: Bool {
            switch self {
            case .cache, .logs, .savedState: false
            default: true
            }
        }
    }

    public let kind: Kind
    public let url: URL
    public let bytes: Int64?
    fileprivate let identity: ItemIdentity
}

public enum AppInventory {
    public static let appRoots: [URL] = [
        URL(fileURLWithPath: "/Applications", isDirectory: true),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
    ]
    static let resultLimit = 400

    public static func scan(runningBundleIDs: Set<String>, isCancelled: () -> Bool) throws -> [InstalledApp] {
        try scan(roots: appRoots, home: FileManager.default.homeDirectoryForCurrentUser,
                 runningBundleIDs: runningBundleIDs, lastUsed: spotlightLastUsed, isCancelled: isCancelled)
    }

    /// Scans only the apps with these bundle identifiers, so a recheck before acting does not size every app.
    public static func scan(onlyBundleIDs: Set<String>, runningBundleIDs: Set<String>,
                            isCancelled: () -> Bool) throws -> [InstalledApp] {
        try scan(roots: appRoots, home: FileManager.default.homeDirectoryForCurrentUser,
                 runningBundleIDs: runningBundleIDs, lastUsed: spotlightLastUsed, only: onlyBundleIDs, isCancelled: isCancelled)
    }

    static func scan(roots: [URL], home: URL, runningBundleIDs: Set<String>, lastUsed: (URL) -> Date?,
                     only: Set<String>? = nil, isCancelled: () -> Bool) throws -> [InstalledApp] {
        var result: [InstalledApp] = []
        var seen = Set<String>()
        for root in roots {
            for app in applicationBundles(in: root) {
                if isCancelled() { throw CancellationError() }
                guard result.count < resultLimit, let info = bundleInfo(app), !seen.contains(app.path),
                      only?.contains(info.bundleID) ?? true,
                      let identity = ItemIdentity(at: app, requireOwner: false) else { continue }
                seen.insert(app.path)
                let related = relatedItems(for: info.bundleID, home: home, isCancelled: isCancelled)
                result.append(InstalledApp(
                    name: info.name, url: app, bundleID: info.bundleID, version: info.version,
                    appBytes: allocation(of: app, isCancelled: isCancelled), lastUsed: lastUsed(app),
                    related: related,
                    protection: protection(for: app, bundleID: info.bundleID, running: runningBundleIDs.contains(info.bundleID)),
                    identity: identity))
            }
        }
        return result
    }

    /// `.app` bundles directly in `root` or one folder below it (for example `/Applications/Utilities`).
    static func applicationBundles(in root: URL) -> [URL] {
        guard isPlainDirectory(root),
              let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        var apps: [URL] = []
        for child in children where isPlainDirectory(child) {
            if child.pathExtension.lowercased() == "app" { apps.append(child); continue }
            let nested = (try? FileManager.default.contentsOfDirectory(at: child, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            apps += nested.filter { $0.pathExtension.lowercased() == "app" && isPlainDirectory($0) }
        }
        return apps.sorted { $0.path < $1.path }
    }

    static func bundleInfo(_ app: URL) -> (bundleID: String, name: String, version: String?)? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard isRegularFile(plist), let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String, isValidBundleID(bundleID) else { return nil }
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
            ?? app.deletingPathExtension().lastPathComponent
        return (bundleID, name, info["CFBundleShortVersionString"] as? String)
    }

    /// Reverse-DNS identifiers only: no path separators, no traversal, no wildcards.
    static func isValidBundleID(_ value: String) -> Bool {
        guard value.count >= 3, value.count <= 255, value.contains("."), !value.hasPrefix("."), !value.hasSuffix("."),
              !value.contains("..") else { return false }
        return value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" || $0 == "_" }
    }

    static func protection(for app: URL, bundleID: String, running: Bool) -> String? {
        if app.path.hasPrefix("/System/") { return "System app" }
        if bundleID.hasPrefix("com.apple.") { return "Apple app" }
        if running { return "Running — quit it first" }
        return nil
    }

    /// Exact bundle-identifier locations only. No name matching.
    static func candidatePaths(for bundleID: String, home: URL) -> [(AppRelatedItem.Kind, URL)] {
        let library = home.appendingPathComponent("Library", isDirectory: true)
        var paths: [(AppRelatedItem.Kind, URL)] = [
            (.cache, library.appendingPathComponent("Caches/\(bundleID)", isDirectory: true)),
            (.applicationSupport, library.appendingPathComponent("Application Support/\(bundleID)", isDirectory: true)),
            (.preferences, library.appendingPathComponent("Preferences/\(bundleID).plist")),
            (.logs, library.appendingPathComponent("Logs/\(bundleID)", isDirectory: true)),
            (.container, library.appendingPathComponent("Containers/\(bundleID)", isDirectory: true)),
            (.savedState, library.appendingPathComponent("Saved Application State/\(bundleID).savedState", isDirectory: true)),
            (.httpStorage, library.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true)),
            (.webKit, library.appendingPathComponent("WebKit/\(bundleID)", isDirectory: true)),
        ]
        // Group containers are named "<team or group>.<bundle id>"; only accept that exact shape.
        let groups = library.appendingPathComponent("Group Containers", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: groups.path) {
            for name in names where isGroupContainer(name, for: bundleID) {
                paths.append((.groupContainer, groups.appendingPathComponent(name, isDirectory: true)))
            }
        }
        return paths
    }

    static func isGroupContainer(_ name: String, for bundleID: String) -> Bool {
        guard name.hasSuffix("." + bundleID) else { return false }
        let prefix = name.dropLast(bundleID.count + 1)
        if prefix == "group" { return true }
        return prefix.count == 10 && prefix.unicodeScalars.allSatisfy { CharacterSet.uppercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0) }
    }

    static func relatedItems(for bundleID: String, home: URL, isCancelled: () -> Bool) -> [AppRelatedItem] {
        guard let homeIdentity = ItemIdentity(at: home, requireOwner: true) else { return [] }
        return candidatePaths(for: bundleID, home: home).compactMap { kind, url in
            guard noSymlinks(in: url, below: home), let identity = ItemIdentity(at: url, requireOwner: true),
                  identity.device == homeIdentity.device else { return nil }
            return AppRelatedItem(kind: kind, url: url, bytes: allocation(of: url, isCancelled: isCancelled), identity: identity)
        }
    }

    // MARK: Moves

    /// Moves the app's cache folder to Trash after checking it is still the same folder.
    public static func moveCacheToTrash(_ app: InstalledApp, isRunning: (String) -> Bool) throws {
        guard let cache = app.cache else { throw AppInventoryError.nothingToMove }
        if isRunning(app.bundleID) { throw AppInventoryError.running(app.name) }
        try moveRelated([cache], of: app, home: FileManager.default.homeDirectoryForCurrentUser, trash: trash)
    }

    /// Moves the app and the chosen related items to Trash. The app goes last, so a failure
    /// on a leftover keeps the app installed.
    public static func uninstall(_ app: InstalledApp, leftovers: [AppRelatedItem], isRunning: (String) -> Bool) throws {
        try uninstall(app, leftovers: leftovers, home: FileManager.default.homeDirectoryForCurrentUser,
                      roots: appRoots, isRunning: isRunning, trash: trash)
    }

    static func uninstall(_ app: InstalledApp, leftovers: [AppRelatedItem], home: URL, roots: [URL],
                          isRunning: (String) -> Bool, trash: (URL) throws -> Void) throws {
        if let protection = protection(for: app.url, bundleID: app.bundleID, running: isRunning(app.bundleID)) {
            throw AppInventoryError.protected(app.name, protection)
        }
        guard roots.contains(where: { root in
                  let parent = app.url.deletingLastPathComponent().path
                  return parent == root.path || app.url.deletingLastPathComponent().deletingLastPathComponent().path == root.path
              }),
              noSymlinks(in: app.url, below: URL(fileURLWithPath: "/")),
              ItemIdentity(at: app.url, requireOwner: false) == app.identity,
              bundleInfo(app.url)?.bundleID == app.bundleID else {
            throw AppInventoryError.changed
        }
        try moveRelated(leftovers, of: app, home: home, trash: trash)
        guard ItemIdentity(at: app.url, requireOwner: false) == app.identity else { throw AppInventoryError.changed }
        try trash(app.url)
    }

    static func moveRelated(_ items: [AppRelatedItem], of app: InstalledApp, home: URL, trash: (URL) throws -> Void) throws {
        let allowed = Dictionary(candidatePaths(for: app.bundleID, home: home).map { ($0.1.path, $0.0) }, uniquingKeysWith: { a, _ in a })
        for item in items {
            guard allowed[item.url.path] == item.kind, noSymlinks(in: item.url, below: home),
                  ItemIdentity(at: item.url, requireOwner: true) == item.identity else {
                throw AppInventoryError.changed
            }
            try trash(item.url)
        }
    }

    private static func trash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    // MARK: Helpers

    static func allocation(of root: URL, limit: Int = 400_000, isCancelled: () -> Bool) -> Int64? {
        var info = stat()
        guard lstat(root.path, &info) == 0 else { return nil }
        let device = info.st_dev
        if info.st_mode & S_IFMT == S_IFREG { return Int64(info.st_blocks) * 512 }
        guard info.st_mode & S_IFMT == S_IFDIR,
              let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [], options: [], errorHandler: { _, _ in true })
        else { return nil }
        var total: Int64 = 0
        var count = 0
        while let url = entries.nextObject() as? URL {
            count += 1
            if count > limit || (count % 2_048 == 0 && isCancelled()) { break }
            guard lstat(url.path, &info) == 0 else { continue }
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK || info.st_dev != device { entries.skipDescendants(); continue }
            if type == S_IFREG { total = add(total, Int64(info.st_blocks) * 512) }
        }
        return total
    }

    static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : sum
    }

    static func noSymlinks(in url: URL, below base: URL) -> Bool {
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        let components = url.pathComponents
        guard url.path.hasPrefix("/"), !components.contains(".."), !components.contains(".") else { return false }
        for component in components.dropFirst() {
            current.appendPathComponent(component)
            var info = stat()
            guard lstat(current.path, &info) == 0 else { return false }
            let inside = base.path == "/" || current.path == base.path || current.path.hasPrefix(base.path + "/")
            if info.st_mode & S_IFMT == S_IFLNK, inside { return false }
        }
        return true
    }

    private static func isPlainDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private static func spotlightLastUsed(_ url: URL) -> Date? {
        guard let item = MDItemCreate(kCFAllocatorDefault, url.path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}

fileprivate struct ItemIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthTime: Int
    let birthNanoseconds: Int

    init?(at url: URL, requireOwner: Bool) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG, !requireOwner || info.st_uid == getuid() else { return nil }
        device = info.st_dev
        inode = info.st_ino
        birthTime = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

public enum AppInventoryError: LocalizedError {
    case changed, nothingToMove, running(String), protected(String, String)

    public var errorDescription: String? {
        switch self {
        case .changed: "The item changed or moved since the scan. Rescan before retrying."
        case .nothingToMove: "There is no cache folder for this app."
        case .running(let name): "\(name) is running. Quit it, then try again."
        case .protected(let name, let reason): "\(name) cannot be removed here: \(reason)."
        }
    }
}


// MARK: Saved snapshot

/// What an app looked like in the last scan, for display only. It carries no identity, so it can
/// never authorise a move: anything done to an app goes through a fresh `InstalledApp`.
public struct AppSnapshot: Codable, Sendable, Equatable, Identifiable {
    public struct Related: Codable, Sendable, Equatable, AppLeftover {
        public let kind: AppRelatedItem.Kind
        public let path: String
        public let bytes: Int64?

        public init(kind: AppRelatedItem.Kind, path: String, bytes: Int64?) {
            self.kind = kind
            self.path = path
            self.bytes = bytes
        }

        public var url: URL { URL(fileURLWithPath: path) }
    }

    public let name: String
    public let path: String
    public let bundleID: String
    public let version: String?
    public let appBytes: Int64?
    public let lastUsed: Date?
    public var protection: String?
    public var related: [Related]

    public init(name: String, path: String, bundleID: String, version: String?, appBytes: Int64?, lastUsed: Date?,
                protection: String?, related: [Related]) {
        self.name = name
        self.path = path
        self.bundleID = bundleID
        self.version = version
        self.appBytes = appBytes
        self.lastUsed = lastUsed
        self.protection = protection
        self.related = related
    }

    public init(_ app: InstalledApp) {
        self.init(name: app.name, path: app.url.path, bundleID: app.bundleID, version: app.version,
                  appBytes: app.appBytes, lastUsed: app.lastUsed, protection: app.protection,
                  related: app.related.map { Related(kind: $0.kind, path: $0.url.path, bytes: $0.bytes) })
    }

    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    /// Stable key for one app: bundle identifier plus location.
    public var id: String { bundleID + "\n" + URL(fileURLWithPath: path).standardizedFileURL.path }
    public var cache: Related? { related.first { $0.kind == .cache } }
    public var relatedBytes: Int64 { related.reduce(0) { AppInventory.add($0, $1.bytes ?? 0) } }
    public var totalBytes: Int64 { AppInventory.add(appBytes ?? 0, relatedBytes) }

    public func isUnused(now: Date, days: Int) -> Bool {
        guard let lastUsed else { return true }
        return now.timeIntervalSince(lastUsed) >= TimeInterval(days) * 86_400
    }

    /// True when a freshly scanned app is the same bundle at the same location.
    public func matches(_ app: InstalledApp) -> Bool {
        bundleID == app.bundleID && URL(fileURLWithPath: path).standardizedFileURL.path == app.url.standardizedFileURL.path
    }

    /// The protection reason as it stands now. A saved "running" reason is stale after a relaunch.
    public func refreshingProtection(runningBundleIDs: Set<String>) -> AppSnapshot {
        var copy = self
        copy.protection = AppInventory.protection(for: url, bundleID: bundleID, running: runningBundleIDs.contains(bundleID))
        return copy
    }
}

/// Something found under an app's bundle identifier.
public protocol AppLeftover {
    var kind: AppRelatedItem.Kind { get }
    var url: URL { get }
}

extension AppRelatedItem: AppLeftover {}

extension AppRelatedItem.Kind {
    /// Leftovers that hold no user data (caches, logs, saved state) start checked; the rest start unchecked.
    public var isCheckedByDefault: Bool { !holdsUserData }
}

extension AppInventory {
    /// Paths of the leftovers that start checked in an app's leftover list. Data a person may want
    /// to keep (`holdsUserData`) is never in it. This is not a selection of the app itself.
    public static func defaultLeftoverSelection<S: Sequence>(_ items: S) -> Set<String> where S.Element: AppLeftover {
        Set(items.filter { $0.kind.isCheckedByDefault }.map { $0.url.path })
    }

    /// The result of matching apps chosen from a (possibly saved) list against a fresh scan.
    public struct Resolution: Sendable {
        public var matched: [(snapshot: AppSnapshot, fresh: InstalledApp)] = []
        public var skipped: [(snapshot: AppSnapshot, reason: String)] = []
    }

    /// Pairs each chosen app with its fresh scan result by bundle identifier and location. An app that
    /// is gone, changed version, or is now protected or running is skipped with a reason.
    public static func resolve(_ chosen: [AppSnapshot], against fresh: [InstalledApp]) -> Resolution {
        var resolution = Resolution()
        for snapshot in chosen {
            guard let app = fresh.first(where: snapshot.matches) else {
                resolution.skipped.append((snapshot, "not found or moved since the scan"))
                continue
            }
            if let protection = app.protection {
                resolution.skipped.append((snapshot, protection.lowercased()))
            } else if app.version != snapshot.version {
                resolution.skipped.append((snapshot, "changed since the scan"))
            } else {
                resolution.matched.append((snapshot, app))
            }
        }
        return resolution
    }
}

extension Array where Element == AppSnapshot {
    /// Drops apps whose bundle is gone, and leftovers that no longer exist.
    public func removingMissing(exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [AppSnapshot] {
        compactMap { app in
            guard exists(app.url) else { return nil }
            var copy = app
            copy.related = app.related.filter { exists($0.url) }
            return copy
        }
    }
}
