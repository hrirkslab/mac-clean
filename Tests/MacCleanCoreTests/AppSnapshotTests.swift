import Foundation
import Testing
@testable import MacCleanCore

struct AppSnapshotTests {
    private func makeSandbox() throws -> (root: URL, apps: URL, home: URL) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("mac-clean-snap-" + UUID().uuidString, isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: apps, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent("Library/Caches"), withIntermediateDirectories: true)
        return (root, apps, home)
    }

    private func makeApp(_ name: String, bundleID: String, version: String = "1.0", in folder: URL) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleName": name, "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try Data(count: 8_192).write(to: contents.appendingPathComponent("MacOS/" + name))
        return app
    }

    private func sampleSnapshot(path: String = "/Applications/Sample.app") -> AppSnapshot {
        AppSnapshot(name: "Sample", path: path, bundleID: "local.test.sample", version: "2.1",
                    appBytes: 1_000, lastUsed: Date(timeIntervalSince1970: 1_700_000_000), protection: nil,
                    related: [
                        .init(kind: .cache, path: "/Users/x/Library/Caches/local.test.sample", bytes: 300),
                        .init(kind: .applicationSupport, path: "/Users/x/Library/Application Support/local.test.sample", bytes: nil),
                    ])
    }

    @Test func snapshotRoundTripsThroughTheScanCache() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("mac-clean-snapcache-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ScanCache(directory: root)
        let savedAt = Date(timeIntervalSince1970: 1_700_000_500)
        var protected = sampleSnapshot(path: "/Applications/Other.app")
        protected.protection = "Apple app"
        try cache.save([sampleSnapshot(), protected], key: ScanCache.Key.applications, savedAt: savedAt)
        let loaded = try #require(cache.load([AppSnapshot].self, key: ScanCache.Key.applications))
        #expect(loaded.value == [sampleSnapshot(), protected])
        #expect(loaded.savedAt == savedAt)
        #expect(loaded.value[0].totalBytes == 1_300)
        #expect(loaded.value[0].cache?.bytes == 300)
    }

    @Test func snapshotOfAScannedAppKeepsDisplayFieldsOnly() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeApp("Sample", bundleID: "local.test.sample", in: apps)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Caches/local.test.sample"), withIntermediateDirectories: true)
        let found = try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: [], lastUsed: { _ in nil }, isCancelled: { false })
        let snapshot = AppSnapshot(try #require(found.first))
        #expect(snapshot.bundleID == "local.test.sample")
        #expect(snapshot.matches(found[0]))
        #expect(snapshot.related.map(\.kind) == [.cache])
        #expect(snapshot.totalBytes == found[0].totalBytes)
    }

    @Test func missingAppsAreDroppedOnLoad() throws {
        let (root, apps, _) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let present = try makeApp("Present", bundleID: "local.test.present", in: apps)
        let gone = apps.appendingPathComponent("Gone.app")
        var kept = sampleSnapshot(path: present.path)
        kept.related.append(.init(kind: .logs, path: root.appendingPathComponent("no-such-log").path, bytes: 5))
        let dropped = sampleSnapshot(path: gone.path)
        let result = [kept, dropped].removingMissing()
        #expect(result.count == 1)
        #expect(result[0].path == present.path)
        // The leftover that no longer exists is dropped; the others were never on disk here either.
        #expect(result[0].related.isEmpty)
    }

    @Test func leftoversThatHoldUserDataStartUnchecked() throws {
        let snapshot = AppSnapshot(name: "S", path: "/Applications/S.app", bundleID: "local.test.s", version: nil,
                                   appBytes: nil, lastUsed: nil, protection: nil,
                                   related: AppRelatedItem.Kind.allCases.map { .init(kind: $0, path: "/x/\($0.rawValue)", bytes: 1) })
        let checked = AppInventory.defaultLeftoverSelection(snapshot.related)
        for item in snapshot.related {
            #expect(checked.contains(item.path) == !item.kind.holdsUserData)
        }
        #expect(checked == ["/x/Cache", "/x/Logs", "/x/Saved State"])
        #expect(!checked.contains("/x/Application Support"))
        #expect(!checked.contains("/x/Preferences"))
        #expect(!checked.contains("/x/Container"))
    }

    @Test func defaultLeftoverSelectionWorksOnLiveScanResults() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeApp("Sample", bundleID: "local.test.sample", in: apps)
        let library = home.appendingPathComponent("Library")
        for path in ["Caches/local.test.sample", "Application Support/local.test.sample", "Logs/local.test.sample"] {
            try FileManager.default.createDirectory(at: library.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let found = try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: [], lastUsed: { _ in nil }, isCancelled: { false })
        let checked = AppInventory.defaultLeftoverSelection(found[0].related)
        #expect(checked == [library.appendingPathComponent("Caches/local.test.sample").path,
                            library.appendingPathComponent("Logs/local.test.sample").path])
    }

    @Test func freshScanForOneBundleIDSkipsOthers() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeApp("One", bundleID: "local.test.one", in: apps)
        _ = try makeApp("Two", bundleID: "local.test.two", in: apps)
        let found = try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: [], lastUsed: { _ in nil },
                                          only: ["local.test.two"], isCancelled: { false })
        #expect(found.map(\.bundleID) == ["local.test.two"])
    }

    @Test func resolveSkipsMissingChangedProtectedAndRunningApps() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeApp("Good", bundleID: "local.test.good", in: apps)
        _ = try makeApp("Moved", bundleID: "local.test.moved", in: apps)
        _ = try makeApp("Newer", bundleID: "local.test.newer", version: "3.0", in: apps)
        _ = try makeApp("Busy", bundleID: "local.test.busy", in: apps)
        _ = try makeApp("Apple", bundleID: "com.apple.fake", in: apps)
        let fresh = try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: ["local.test.busy"],
                                          lastUsed: { _ in nil }, isCancelled: { false })
        func snap(_ name: String, _ id: String, version: String = "1.0", folder: URL = apps) -> AppSnapshot {
            AppSnapshot(name: name, path: folder.appendingPathComponent(name + ".app").path, bundleID: id, version: version,
                        appBytes: nil, lastUsed: nil, protection: nil, related: [])
        }
        let chosen = [snap("Good", "local.test.good"),
                      snap("Moved", "local.test.moved", folder: root.appendingPathComponent("elsewhere")),
                      snap("Newer", "local.test.newer", version: "2.0"),
                      snap("Busy", "local.test.busy"),
                      snap("Apple", "com.apple.fake")]
        let resolution = AppInventory.resolve(chosen, against: fresh)
        #expect(resolution.matched.map(\.snapshot.name) == ["Good"])
        #expect(resolution.skipped.map(\.snapshot.name) == ["Moved", "Newer", "Busy", "Apple"])
        #expect(resolution.skipped[2].reason.contains("running"))
        #expect(resolution.skipped[3].reason == "apple app")
    }

    @Test func refreshingProtectionDropsAStaleRunningReason() {
        var stale = sampleSnapshot()
        stale.protection = "Running — quit it first"
        #expect(stale.refreshingProtection(runningBundleIDs: []).protection == nil)
        #expect(stale.refreshingProtection(runningBundleIDs: ["local.test.sample"]).protection == "Running — quit it first")
    }
}
