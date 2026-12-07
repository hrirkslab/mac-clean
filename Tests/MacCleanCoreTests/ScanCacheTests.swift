import Foundation
import Testing
@testable import MacCleanCore

struct ScanCacheTests {
    private struct Sample: Codable, Equatable { let name: String; let count: Int }

    private let savedAt = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: Store

    @Test func roundTripsValueAndSavedAt() throws {
        try withFixture { root in
            let cache = ScanCache(directory: root.appending(path: "cache", directoryHint: .isDirectory))
            #expect(cache.load(Sample.self, key: "page") == nil)
            try cache.save(Sample(name: "a", count: 2), key: "page", savedAt: savedAt)
            let loaded = try #require(cache.load(Sample.self, key: "page"))
            #expect(loaded.value == Sample(name: "a", count: 2))
            #expect(loaded.savedAt == savedAt)
        }
    }

    @Test func savesOneFilePerKeyAndOverwritesAtomically() throws {
        try withFixture { root in
            let directory = root.appending(path: "cache", directoryHint: .isDirectory)
            let cache = ScanCache(directory: directory)
            try cache.save(Sample(name: "a", count: 1), key: "one", savedAt: savedAt)
            try cache.save(Sample(name: "b", count: 2), key: "two", savedAt: savedAt)
            try cache.save(Sample(name: "c", count: 3), key: "one", savedAt: savedAt)
            #expect(try cache.load(Sample.self, key: "one")?.value.name == "c")
            #expect(try cache.load(Sample.self, key: "two")?.value.name == "b")
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            #expect(files == ["one.json", "two.json"])
        }
    }

    @Test func versionMismatchReadsAsMissingAndDeletesTheFile() throws {
        try withFixture { root in
            let directory = root.appending(path: "cache", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "page.json")
            let json = #"{"schemaVersion":\#(ScanCache.schemaVersion + 1),"savedAt":"2023-11-14T22:13:20Z","value":{"name":"a","count":1}}"#
            try Data(json.utf8).write(to: file)
            let cache = ScanCache(directory: directory)
            #expect(cache.load(Sample.self, key: "page") == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func corruptFileReadsAsMissingAndIsRemoved() throws {
        try withFixture { root in
            let directory = root.appending(path: "cache", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "page.json")
            try Data("{ not json".utf8).write(to: file)
            let cache = ScanCache(directory: directory)
            #expect(cache.load(Sample.self, key: "page") == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))

            // A well-formed file whose value no longer matches the type is discarded too.
            try cache.save(["not", "a", "sample"], key: "page", savedAt: savedAt)
            #expect(cache.load(Sample.self, key: "page") == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func clearAllRemovesEverySavedResult() throws {
        try withFixture { root in
            let directory = root.appending(path: "cache", directoryHint: .isDirectory)
            let cache = ScanCache(directory: directory)
            try cache.save(Sample(name: "a", count: 1), key: "one")
            try cache.save(Sample(name: "b", count: 2), key: "two")
            cache.clearAll()
            #expect(cache.load(Sample.self, key: "one") == nil)
            #expect(cache.load(Sample.self, key: "two") == nil)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            cache.clearAll()   // already empty: no error
            try cache.save(Sample(name: "c", count: 3), key: "one")
            #expect(cache.load(Sample.self, key: "one")?.value.name == "c")
        }
    }

    @Test func backgroundSaveLandsAndClearAllWinsOverQueuedWrites() throws {
        try withFixture { root in
            let cache = ScanCache(directory: root.appending(path: "cache", directoryHint: .isDirectory))
            cache.saveInBackground(Sample(name: "a", count: 1), key: "page", savedAt: savedAt)
            cache.flush()
            #expect(cache.load(Sample.self, key: "page")?.savedAt == savedAt)
            cache.saveInBackground(Sample(name: "b", count: 2), key: "page")
            cache.clearAll()
            #expect(cache.load(Sample.self, key: "page") == nil)
        }
    }

    @Test func keysCannotLeaveTheCacheDirectory() throws {
        try withFixture { root in
            let directory = root.appending(path: "cache", directoryHint: .isDirectory)
            let cache = ScanCache(directory: directory)
            try cache.save(Sample(name: "x", count: 1), key: "../escape/../../evil")
            #expect(cache.fileURL(for: "../a").deletingLastPathComponent().path == directory.path)
            #expect(cache.fileURL(for: ".hidden").lastPathComponent == "_.hidden.json")
            #expect(cache.fileURL(for: "").lastPathComponent == "_.json")
            let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(contents.count == 1)
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "evil.json").path))
        }
    }

    @Test func folderKeysAreStablePerStandardizedPath() {
        let a = ScanCache.key(forFolder: URL(fileURLWithPath: "/Users/me/Projects/../Documents"))
        let b = ScanCache.key(forFolder: URL(fileURLWithPath: "/Users/me/Documents/"))
        let c = ScanCache.key(forFolder: URL(fileURLWithPath: "/Users/me/Downloads"))
        #expect(a == b)
        #expect(a != c)
        #expect(a.hasPrefix("folder-"))
        #expect(!a.contains("/") && !a.contains("Documents"))
    }

    // MARK: Codable round trips

    @Test func dashboardReportRoundTrips() throws {
        let report = DashboardReport(
            items: [DashboardItem(name: "Library", url: URL(fileURLWithPath: "/Users/me/Library", isDirectory: true),
                                  logicalBytes: 10, allocatedBytes: 12)],
            skippedCount: 3,
            repositoryGroups: [RepositoryGroup(remote: "github.com/a/b",
                                               locations: [URL(fileURLWithPath: "/a/b"), URL(fileURLWithPath: "/c/b")])])
        let back = try roundTrip(report)
        #expect(back.items.map(\.name) == ["Library"])
        #expect(back.items.first?.url == report.items.first?.url)
        #expect(back.items.first?.logicalBytes == 10)
        #expect(back.items.first?.allocatedBytes == 12)
        #expect(back.skippedCount == 3)
        #expect(back.repositoryGroups.first?.remote == "github.com/a/b")
        #expect(back.repositoryGroups.first?.locations == report.repositoryGroups.first?.locations)
    }

    @Test func scanResultRoundTrips() throws {
        let entry = StorageEntry(url: URL(fileURLWithPath: "/f/a.bin"), logicalBytes: 5, modifiedAt: savedAt, isDirectory: false)
        let folder = StorageEntry(url: URL(fileURLWithPath: "/f/dir", isDirectory: true), logicalBytes: 9, modifiedAt: nil, isDirectory: true)
        let result = ScanResult(folder: URL(fileURLWithPath: "/f", isDirectory: true), logicalBytes: 14, fileCount: 2,
                                skippedCount: 1, entries: [entry, folder], largeFiles: [entry])
        let back = try roundTrip(result)
        #expect(back.folder == result.folder)
        #expect(back.logicalBytes == 14 && back.fileCount == 2 && back.skippedCount == 1)
        #expect(back.entries.map(\.url) == [entry.url, folder.url])
        #expect(back.entries[0].modifiedAt == savedAt)
        #expect(back.entries[1].modifiedAt == nil && back.entries[1].isDirectory)
        #expect(back.largeFiles.map(\.logicalBytes) == [5])
    }

    @Test func storageAdviceItemRoundTrips() throws {
        let json = """
        [{"kind":"developer","url":"file:///p/build","allocatedBytes":42,"detail":"Build output","activity":null},
         {"kind":"application","url":"file:///Applications/X.app","detail":"Opened lately","activity":"2023-11-14T22:13:20Z"}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let items = try decoder.decode([StorageAdviceItem].self, from: Data(json.utf8))
        let back = try roundTrip(items)
        #expect(back.map(\.kind) == [.developer, .application])
        #expect(back.map(\.url.path) == ["/p/build", "/Applications/X.app"])
        #expect(back[0].allocatedBytes == 42 && back[1].allocatedBytes == nil)
        #expect(back.map(\.detail) == ["Build output", "Opened lately"])
    }

    @Test func cacheEntryRoundTripsWithoutAnyIdentity() throws {
        let entry = CachedCacheEntry(title: "npm cache", url: URL(fileURLWithPath: "/h/.npm/_cacache", isDirectory: true),
                                     allocatedBytes: 77, detail: "npm redownloads")
        #expect(try roundTrip([entry]) == [entry])
        let text = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
        #expect(!text.contains("identity") && !text.contains("scope") && !text.contains("inode"))
    }

    @Test func containerSnapshotRoundTripsAndMatchesByNameAndKind() throws {
        let resource = ContainerResource(category: .danglingImage, id: "sha256:abc", name: "<none>", detail: "old",
                                         bytes: 100, labels: ["a": "b"], tags: ["repo:tag"])
        let snapshot = ContainerReportSnapshot(engineName: "Test", engineKind: "docker", resources: [resource],
                                               usage: [ContainerUsageRow(type: "Images", size: "1GB", reclaimable: "1GB")],
                                               runningContainers: 2)
        let back = try roundTrip(snapshot)
        #expect(back == snapshot)
        #expect(back.resources.first?.category == .danglingImage)
        #expect(back.resources.first?.tags == ["repo:tag"])
        #expect(back.matches(.placeholder(engine: .docker)))
        #expect(!back.matches(.placeholder(engine: .podman)))

        let report = ContainerInventoryReport(target: .placeholder(engine: .docker), snapshot: snapshot)
        #expect(report.resources == [resource] && report.runningContainers == 2)
        #expect(ContainerReportSnapshot(report) == snapshot)
        let text = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!text.contains("endpoint") && !text.contains("socket"))
    }

    // MARK: Dropping rows that are gone

    @Test func dashboardReportDropsMissingRowsAndBrokenRepositoryGroups() {
        let keep = URL(fileURLWithPath: "/keep"), gone = URL(fileURLWithPath: "/gone")
        let other = URL(fileURLWithPath: "/other")
        let report = DashboardReport(
            items: [DashboardItem(name: "Keep", url: keep, logicalBytes: 1, allocatedBytes: 1),
                    DashboardItem(name: "Gone", url: gone, logicalBytes: 1, allocatedBytes: 1)],
            skippedCount: 4,
            repositoryGroups: [RepositoryGroup(remote: "r1", locations: [keep, other]),
                               RepositoryGroup(remote: "r2", locations: [keep, gone])])
        let kept = report.removingMissing { $0 != gone }
        #expect(kept.items.map(\.name) == ["Keep"])
        #expect(kept.skippedCount == 4)
        #expect(kept.repositoryGroups.map(\.remote) == ["r1"])
    }

    @Test func scanResultDropsMissingRowsAndLowersTotals() {
        let dir = URL(fileURLWithPath: "/f/gone-dir", isDirectory: true)
        let insideGone = URL(fileURLWithPath: "/f/gone-dir/big.bin")
        let goneFile = URL(fileURLWithPath: "/f/gone.bin")
        let kept = URL(fileURLWithPath: "/f/kept.bin")
        func entry(_ url: URL, _ bytes: Int64, directory: Bool = false) -> StorageEntry {
            StorageEntry(url: url, logicalBytes: bytes, modifiedAt: nil, isDirectory: directory)
        }
        let result = ScanResult(folder: URL(fileURLWithPath: "/f", isDirectory: true), logicalBytes: 1_000, fileCount: 50,
                                skippedCount: 2,
                                entries: [entry(dir, 300, directory: true), entry(goneFile, 100), entry(kept, 50)],
                                largeFiles: [entry(insideGone, 250), entry(goneFile, 100), entry(kept, 50)])
        let gone: Set<URL> = [dir, insideGone, goneFile]
        let (adjusted, dropped) = result.removingMissing { !gone.contains($0) }
        #expect(adjusted.entries.map(\.url) == [kept])
        #expect(adjusted.largeFiles.map(\.url) == [kept])
        #expect(dropped == 4)
        // The folder (300, containing the 250 file) and the 100-byte file are gone.
        #expect(adjusted.logicalBytes == 600)
        #expect(adjusted.fileCount == 49)
        #expect(adjusted.skippedCount == 2)

        let untouched = result.removingMissing { _ in true }
        #expect(untouched.dropped == 0 && untouched.result.logicalBytes == 1_000 && untouched.result.fileCount == 50)
        let everything = result.removingMissing { _ in false }
        #expect(everything.result.logicalBytes >= 0 && everything.result.fileCount >= 0)
    }

    @Test func adviceDropsMissingPaths() throws {
        let json = """
        [{"kind":"archive","url":"file:///a","detail":"x","activity":null},
         {"kind":"archive","url":"file:///b","detail":"y","activity":null}]
        """
        let items = try JSONDecoder().decode([StorageAdviceItem].self, from: Data(json.utf8))
        #expect(items.removingMissing { $0.path == "/b" }.map(\.url.path) == ["/b"])
    }

    @Test func restoredCacheRowsAreRebuiltFromTheFileSystem() throws {
        try withFixture { root in
            let present = root.appending(path: "present", directoryHint: .isDirectory)
            let gone = root.appending(path: "gone", directoryHint: .isDirectory)
            let file = root.appending(path: "plain-file")
            try FileManager.default.createDirectory(at: present, withIntermediateDirectories: false)
            try Data(count: 8).write(to: file)
            let scope = try CacheScope(title: "Fixture", detail: "real detail", parent: root,
                                       leafNames: ["present", "gone", "plain-file"])
            let elsewhere = URL(fileURLWithPath: "/private/tmp/not-in-scope", isDirectory: true)
            let entries = [
                CachedCacheEntry(title: "Forged title", url: present, allocatedBytes: 123, detail: "forged detail"),
                CachedCacheEntry(title: "x", url: gone, allocatedBytes: 1, detail: "x"),
                CachedCacheEntry(title: "x", url: file, allocatedBytes: 1, detail: "x"),
                CachedCacheEntry(title: "x", url: elsewhere, allocatedBytes: 1, detail: "x"),
            ]
            let restored = CacheCleanup.restore(entries, scopes: [scope])
            #expect(restored.map(\.url) == [present])
            // Title and detail come from the live scope, not from the saved file.
            #expect(restored.first?.title == "Fixture" && restored.first?.detail == "real detail")
            #expect(restored.first?.allocatedBytes == 123)
            // A restored candidate still passes through the normal recheck before it is trashed.
            var trashed: URL?
            try CacheCleanup.move(try #require(restored.first)) { trashed = $0 }
            #expect(trashed == present)
            try FileManager.default.removeItem(at: present)
            #expect(throws: Error.self) { try CacheCleanup.move(try #require(restored.first)) { _ in } }
        }
    }

    // MARK: Helpers

    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Value.self, from: encoder.encode(value))
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "ScanCacheTests-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
