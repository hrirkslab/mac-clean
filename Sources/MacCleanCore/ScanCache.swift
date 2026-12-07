import CryptoKit
import Foundation

/// A value loaded from the scan cache, with the time it was saved.
public struct CachedScan<Value> {
    public let value: Value
    public let savedAt: Date

    public init(value: Value, savedAt: Date) {
        self.value = value
        self.savedAt = savedAt
    }
}

extension CachedScan: Sendable where Value: Sendable {}

/// Saves what each page last analysed as one JSON file per key, so it can be shown again after a
/// relaunch. A file holds `{ schemaVersion, savedAt, value }`. Files that cannot be decoded, or
/// that were written by another schema version, are deleted and read as missing.
///
/// Cached values are only a display snapshot. Nothing here is a permission to act on a path:
/// callers must re-check anything they act on.
public struct ScanCache: Sendable {
    /// Bump when a persisted type changes shape. Older files are then discarded.
    public static let schemaVersion = 1

    /// `~/Library/Application Support/MacClean/ScanCache`.
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacClean/ScanCache", isDirectory: true)
    }

    public static let shared = ScanCache()

    public let directory: URL

    /// One serial queue for every cache, so a background write can never land after `clearAll()`.
    private static let queue = DispatchQueue(label: "MacClean.ScanCache", qos: .utility)

    public init(directory: URL = ScanCache.defaultDirectory) {
        self.directory = directory
    }

    // MARK: Keys

    /// Key for a folder's scan: its standardized path, hashed so it is a safe file name.
    public static func key(forFolder folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8))
        return "folder-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The file a key is stored in. Anything outside `A-Z a-z 0-9 - _ .` is replaced, so a key can
    /// never leave the cache directory.
    func fileURL(for key: String) -> URL {
        var name = String(key.unicodeScalars.map { scalar -> Character in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ".": Character(scalar)
            default: "_"
            }
        })
        if name.isEmpty || name.hasPrefix(".") { name = "_" + name }
        return directory.appendingPathComponent(name + ".json", isDirectory: false)
    }

    // MARK: Reading

    /// Returns the saved value, or nil when there is none, it cannot be decoded, or it was written
    /// by another schema version (the file is deleted in the last two cases).
    public func load<Value: Decodable>(_ type: Value.Type, key: String) -> CachedScan<Value>? {
        let file = fileURL(for: key)
        return Self.queue.sync { () -> CachedScan<Value>? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            let decoder = Self.makeDecoder()
            guard let header = try? decoder.decode(Header.self, from: data), header.schemaVersion == Self.schemaVersion,
                  let envelope = try? decoder.decode(ReadEnvelope<Value>.self, from: data) else {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return CachedScan(value: envelope.value, savedAt: envelope.savedAt)
        }
    }

    // MARK: Writing

    /// Writes synchronously and atomically. Use `saveInBackground` from the main thread.
    public func save<Value: Encodable>(_ value: Value, key: String, savedAt: Date = Date()) throws {
        let file = fileURL(for: key)
        try Self.queue.sync { try write(value, to: file, savedAt: savedAt) }
    }

    /// Encodes and writes on a background queue. Failures are ignored: the cache is best effort.
    public func saveInBackground<Value: Encodable & Sendable>(_ value: Value, key: String, savedAt: Date = Date()) {
        let file = fileURL(for: key)
        let cache = self
        Self.queue.async { try? cache.write(value, to: file, savedAt: savedAt) }
    }

    /// Waits for queued background writes. For tests.
    public func flush() { Self.queue.sync {} }

    private func write<Value: Encodable>(_ value: Value, to file: URL, savedAt: Date) throws {
        let encoder = Self.makeEncoder()
        let data = try encoder.encode(WriteEnvelope(schemaVersion: Self.schemaVersion, savedAt: savedAt, value: value))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
    }

    // MARK: Removing

    public func remove(key: String) {
        let file = fileURL(for: key)
        Self.queue.sync { try? FileManager.default.removeItem(at: file) }
    }

    /// Deletes every saved result (the whole cache directory).
    public func clearAll() {
        Self.queue.sync { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: Coding

    private struct Header: Decodable {
        let schemaVersion: Int
        let savedAt: Date
    }

    private struct WriteEnvelope<Value: Encodable>: Encodable {
        let schemaVersion: Int
        let savedAt: Date
        let value: Value
    }

    private struct ReadEnvelope<Value: Decodable>: Decodable {
        let schemaVersion: Int
        let savedAt: Date
        let value: Value
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// The folder the Folder Explorer page showed last, so it can reopen its saved scan after a relaunch.
public struct LastExplorerFolder: Codable, Sendable, Equatable {
    public let path: String
    public init(path: String) { self.path = path }
}

extension ScanCache {
    /// Cache keys, one per page.
    public enum Key {
        public static let dashboard = "dashboard"
        public static let caches = "caches"
        public static let advice = "advice"
        public static let downloads = "downloads"
        public static let containers = "containers"
        public static let applications = "applications"
        public static let lastExplorerFolder = "folder-explorer-last"
    }
}

// MARK: Dropping rows that no longer exist

/// Whether a saved path still exists; injectable for tests.
public typealias PathExists = (URL) -> Bool

public func defaultPathExists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

extension DashboardReport {
    /// Drops storage rows and repository checkouts that no longer exist. A group left with fewer
    /// than two checkouts no longer shares an origin and is dropped.
    public func removingMissing(exists: PathExists = defaultPathExists) -> DashboardReport {
        let groups = repositoryGroups.compactMap { group -> RepositoryGroup? in
            let remaining = group.locations.filter(exists)
            return remaining.count >= 2 ? RepositoryGroup(remote: group.remote, locations: remaining) : nil
        }
        return DashboardReport(items: items.filter { exists($0.url) }, skippedCount: skippedCount, repositoryGroups: groups)
    }
}

extension ScanResult {
    /// Drops entries that no longer exist and lowers the totals by what they accounted for. Entries
    /// are only the largest items, so the adjusted totals are approximate; `dropped` says how many
    /// rows went.
    public func removingMissing(exists: PathExists = defaultPathExists) -> (result: ScanResult, dropped: Int) {
        let goneEntries = entries.filter { !exists($0.url) }
        let goneDirectories = goneEntries.filter(\.isDirectory).map { $0.url.standardizedFileURL.path + "/" }
        // A large file inside a vanished folder is already part of that folder's bytes.
        let goneFiles = largeFiles.filter { file in
            !exists(file.url) && !goneDirectories.contains { file.url.standardizedFileURL.path.hasPrefix($0) }
        }
        let goneNonDirectories = goneEntries.filter { !$0.isDirectory }
        let lostBytes = (goneEntries + goneFiles.filter { file in !goneEntries.contains { $0.url == file.url } })
            .reduce(Int64(0)) { $0 &+ max(0, $1.logicalBytes) }
        let lostFiles = Set((goneNonDirectories + goneFiles).map { $0.url.standardizedFileURL.path }).count
        let keptEntries = entries.filter { exists($0.url) }
        let keptLarge = largeFiles.filter { exists($0.url) }
        let dropped = (entries.count - keptEntries.count) + (largeFiles.count - keptLarge.count)
        let adjusted = ScanResult(folder: folder, logicalBytes: max(0, logicalBytes - lostBytes),
                                  fileCount: max(0, fileCount - lostFiles), skippedCount: skippedCount,
                                  entries: keptEntries, largeFiles: keptLarge)
        return (adjusted, dropped)
    }
}

extension Array where Element == StorageAdviceItem {
    /// Drops advice for paths that no longer exist.
    public func removingMissing(exists: PathExists = defaultPathExists) -> [StorageAdviceItem] {
        filter { exists($0.url) }
    }
}
