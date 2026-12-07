import Foundation
import Testing
@testable import MacCleanCore

struct AppInventoryTests {
    private func makeSandbox() throws -> (root: URL, apps: URL, home: URL) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("mac-clean-apps-" + UUID().uuidString, isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: apps, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent("Library/Caches"), withIntermediateDirectories: true)
        return (root, apps, home)
    }

    private func makeApp(_ name: String, bundleID: String, in folder: URL) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleName": name, "CFBundleShortVersionString": "1.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try Data(count: 8_192).write(to: contents.appendingPathComponent("MacOS/" + name))
        return app
    }

    @Test func findsRelatedItemsByExactBundleIdentifierOnly() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeApp("Sample", bundleID: "local.test.sample", in: apps)
        let fm = FileManager.default
        let library = home.appendingPathComponent("Library")
        try fm.createDirectory(at: library.appendingPathComponent("Caches/local.test.sample"), withIntermediateDirectories: true)
        try Data(count: 4_096).write(to: library.appendingPathComponent("Caches/local.test.sample/blob"))
        try fm.createDirectory(at: library.appendingPathComponent("Caches/local.test.sample.helper"), withIntermediateDirectories: true)
        try fm.createDirectory(at: library.appendingPathComponent("Application Support/Sample"), withIntermediateDirectories: true)
        try fm.createDirectory(at: library.appendingPathComponent("Preferences"), withIntermediateDirectories: true)
        try Data().write(to: library.appendingPathComponent("Preferences/local.test.sample.plist"))
        try fm.createDirectory(at: library.appendingPathComponent("Group Containers/ABCDE12345.local.test.sample"), withIntermediateDirectories: true)
        try fm.createDirectory(at: library.appendingPathComponent("Group Containers/other.local.test.sample"), withIntermediateDirectories: true)

        let found = try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: [], lastUsed: { _ in nil }, isCancelled: { false })
        #expect(found.count == 1)
        let kinds = Set(found[0].related.map(\.kind))
        #expect(kinds == [.cache, .preferences, .groupContainer])
        #expect(found[0].related.allSatisfy { !$0.url.path.contains("helper") && !$0.url.path.contains("other.") })
        #expect(found[0].cache?.bytes ?? 0 >= 4_096)
        #expect(found[0].protection == nil)
        #expect(found[0].isUnused(now: Date(), days: 90))
    }

    @Test func refusesAppleRunningAndChangedApps() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeApp("Apple", bundleID: "com.apple.fake", in: apps)
        let sample = try makeApp("Sample", bundleID: "local.test.sample", in: apps)
        let found = try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: ["local.test.sample"], lastUsed: { _ in nil }, isCancelled: { false })
        let apple = try #require(found.first { $0.bundleID == "com.apple.fake" })
        let app = try #require(found.first { $0.bundleID == "local.test.sample" })
        #expect(apple.protection == "Apple app")
        var trashed: [URL] = []
        #expect(throws: AppInventoryError.self) {
            try AppInventory.uninstall(app, leftovers: [], home: home, roots: [apps], isRunning: { _ in true }, trash: { trashed.append($0) })
        }
        // Replace the bundle: the identity check must refuse it.
        try FileManager.default.removeItem(at: sample)
        _ = try makeApp("Sample", bundleID: "local.test.sample", in: apps)
        #expect(throws: AppInventoryError.self) {
            try AppInventory.uninstall(app, leftovers: [], home: home, roots: [apps], isRunning: { _ in false }, trash: { trashed.append($0) })
        }
        #expect(trashed.isEmpty)
    }

    @Test func uninstallMovesChosenLeftoversThenTheApp() throws {
        let (root, apps, home) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        _ = try makeApp("Sample", bundleID: "local.test.sample", in: apps)
        try fm.createDirectory(at: home.appendingPathComponent("Library/Caches/local.test.sample"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent("Library/Logs/local.test.sample"), withIntermediateDirectories: true)
        let app = try #require(try AppInventory.scan(roots: [apps], home: home, runningBundleIDs: [], lastUsed: { _ in nil }, isCancelled: { false }).first)
        var trashed: [String] = []
        let cache = try #require(app.cache)
        try AppInventory.uninstall(app, leftovers: [cache], home: home, roots: [apps], isRunning: { _ in false },
                                   trash: { trashed.append($0.lastPathComponent) })
        #expect(trashed == ["local.test.sample", "Sample.app"])
    }

    @Test func rejectsSuspiciousIdentifiers() {
        #expect(AppInventory.isValidBundleID("com.example.App-2"))
        for bad in ["../evil", "com/example", "*", ".hidden", "com..x", "noDots"] { #expect(!AppInventory.isValidBundleID(bad)) }
        #expect(AppInventory.isGroupContainer("group.com.example.app", for: "com.example.app"))
        #expect(!AppInventory.isGroupContainer("xgroup.com.example.app", for: "com.example.app"))
    }
}
