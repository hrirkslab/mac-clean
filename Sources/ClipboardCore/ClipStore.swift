import Foundation
import ImageIO
import SQLite3

public struct ClipStoreError: Error, CustomStringConvertible {
    public let description: String
}

public struct ClipSource: Sendable, Equatable {
    public let bundleIdentifier: String
    public let name: String

    public init(bundleIdentifier: String, name: String) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
    }
}

public struct ClipItem: Sendable, Identifiable, Equatable {
    public let id: Int64
    public let kind: ClipKind
    public let preview: String
    public let contentHash: String
    public let createdAt: Date
    public let lastUsedAt: Date
    public let payloads: [String: Data]
    public let isPinned: Bool
    public let source: ClipSource?
    public var snapshot: PasteboardSnapshot { PasteboardSnapshot(kind: kind, preview: preview, payloads: payloads) }
}

public struct ClipSummary: Sendable, Identifiable, Equatable {
    public let id: Int64
    public let kind: ClipKind
    public let preview: String
    public let createdAt: Date
    public let lastUsedAt: Date
    public let isPinned: Bool
    public let byteCount: Int
    public let thumbnail: Data?
    public let source: ClipSource?
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class ClipStore: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/ClipHistory/history.sqlite")
    }
    public static let retention: TimeInterval = 15 * 86_400
    public static let maxItems = 500
    public static let maxImageBytes = 200 * 1024 * 1024
    static let thumbnailMaxPixels = 96

    private var db: OpaquePointer?
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private let imageByteCap: Int

    public init(url: URL = ClipStore.defaultURL, now: @escaping @Sendable () -> Date = { Date() },
                maxImageBytes: Int = ClipStore.maxImageBytes) throws {
        self.now = now
        self.imageByteCap = maxImageBytes
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw ClipStoreError(description: "Cannot open database: \(message)")
        }
        db = handle
        sqlite3_busy_timeout(handle, 5_000)
        do {
            try exec("PRAGMA journal_mode=WAL")
            try exec("PRAGMA foreign_keys=ON")
            try migrate()
            try backfillThumbnails()
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: Public API

    @discardableResult
    public func save(_ snapshot: PasteboardSnapshot, source: ClipSource? = nil) throws -> ClipItem {
        try locked {
            let stamp = now().timeIntervalSince1970
            let sourceID = source.map { Param.text($0.bundleIdentifier) } ?? .null
            let sourceName = source.map { Param.text($0.name) } ?? .null
            let sourceSearch = source.map { Param.text("\($0.name)\n\($0.bundleIdentifier)".lowercased()) } ?? .null
            try exec("BEGIN IMMEDIATE")
            do {
                var id: Int64?
                try query("SELECT id FROM clips WHERE content_hash = ?1", [.text(snapshot.contentHash)]) { stmt in
                    id = sqlite3_column_int64(stmt, 0)
                }
                if let existing = id {
                    try run("""
                        UPDATE clips SET last_used_at = ?1,
                            source_bundle_identifier = COALESCE(?2, source_bundle_identifier),
                            source_name = COALESCE(?3, source_name),
                            source_search_text = COALESCE(?4, source_search_text)
                        WHERE id = ?5
                        """, [.double(stamp), sourceID, sourceName, sourceSearch, .int(existing)])
                } else {
                    try run("""
                        INSERT INTO clips(kind, content_hash, preview, created_at, last_used_at, search_text, thumbnail,
                                          source_bundle_identifier, source_name, source_search_text)
                        VALUES(?1,?2,?3,?4,?4,?5,?6,?7,?8,?9)
                        """,
                            [.text(snapshot.kind.rawValue), .text(snapshot.contentHash), .text(snapshot.preview), .double(stamp),
                             .text(Self.searchText(for: snapshot)),
                             Self.thumbnail(for: snapshot).map { .blob($0) } ?? .null,
                             sourceID, sourceName, sourceSearch])
                    let newID = sqlite3_last_insert_rowid(db)
                    for (type, data) in snapshot.payloads {
                        try run("INSERT INTO clip_payloads(clip_id, type, data) VALUES(?1,?2,?3)",
                                [.int(newID), .text(type), .blob(data)])
                    }
                    id = newID
                }
                try exec("COMMIT")
                guard let id, let item = try fetch(id: id) else { throw ClipStoreError(description: "Saved clip vanished") }
                if snapshot.kind == .image { try enforceImageCap() }
                return item
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    public func recent(limit: Int = 25) throws -> [ClipItem] {
        try locked {
            var ids: [Int64] = []
            try query("SELECT id FROM clips ORDER BY pinned DESC, last_used_at DESC, id DESC LIMIT ?1", [.int(Int64(max(0, limit)))]) { stmt in
                ids.append(sqlite3_column_int64(stmt, 0))
            }
            return try ids.compactMap { try fetch(id: $0) }
        }
    }

    public func item(id: Int64) throws -> ClipItem? {
        try locked { try fetch(id: id) }
    }

    public func markUsed(id: Int64) throws {
        try locked {
            try run("UPDATE clips SET last_used_at = ?1 WHERE id = ?2", [.double(now().timeIntervalSince1970), .int(id)])
        }
    }

    public func delete(id: Int64) throws {
        try locked { try run("DELETE FROM clips WHERE id = ?1", [.int(id)]) }
    }

    public func clearAll(keepPinned: Bool = true) throws {
        try locked {
            try run(keepPinned ? "DELETE FROM clips WHERE pinned = 0" : "DELETE FROM clips", [])
            try exec("VACUUM")
        }
    }

    @discardableResult
    public func purge(olderThan age: TimeInterval? = ClipStore.retention) throws -> Int {
        try locked {
            var removed = 0
            if let age {
                let cutoff = now().timeIntervalSince1970 - age
                try run("DELETE FROM clips WHERE pinned = 0 AND last_used_at < ?1", [.double(cutoff)])
                removed += Int(sqlite3_changes(db))
            }
            try run("""
                DELETE FROM clips WHERE pinned = 0 AND id NOT IN
                (SELECT id FROM clips WHERE pinned = 0 ORDER BY last_used_at DESC, id DESC LIMIT ?1)
                """, [.int(Int64(Self.maxItems))])
            removed += Int(sqlite3_changes(db))
            removed += try enforceImageCap()
            if removed > 0 { try exec("VACUUM") }
            return removed
        }
    }

    public func setPinned(id: Int64, _ pinned: Bool) throws {
        try locked { try run("UPDATE clips SET pinned = ?1 WHERE id = ?2", [.int(pinned ? 1 : 0), .int(id)]) }
    }

    /// Pinned first (unless `pinnedFirst` is false), then newest `last_used_at`; with `pinnedOnly`, pinned items
    /// oldest first. Never loads payload blobs.
    public func summaries(matching query: String = "", kinds: Set<ClipKind>? = nil, pinnedOnly: Bool = false,
                          pinnedFirst: Bool = true, limit: Int = ClipStore.maxItems) throws -> [ClipSummary] {
        if let kinds, kinds.isEmpty { return [] }
        return try locked {
            var conditions: [String] = []
            var params: [Param] = []
            if !query.isEmpty {
                var escaped = ""
                for ch in query.lowercased() {
                    if ch == "\\" || ch == "%" || ch == "_" { escaped.append("\\") }
                    escaped.append(ch)
                }
                params.append(.text("%" + escaped + "%"))
                let searchParam = params.count
                conditions.append("""
                    (search_text LIKE ?\(searchParam) ESCAPE '\\'
                     OR source_search_text LIKE ?\(searchParam) ESCAPE '\\')
                    """)
            }
            if let kinds {
                let names = kinds.map(\.rawValue).sorted()
                var marks: [String] = []
                for name in names { params.append(.text(name)); marks.append("?\(params.count)") }
                conditions.append("kind IN (\(marks.joined(separator: ",")))")
            }
            if pinnedOnly { conditions.append("pinned = 1") }
            // Pinned-only lists keep a stable order (oldest clip first) so their numbering survives use.
            let order = pinnedOnly ? "id ASC" : pinnedFirst ? "pinned DESC, last_used_at DESC, id DESC" : "last_used_at DESC, id DESC"
            params.append(.int(Int64(max(0, limit))))
            let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
            let sql = """
                SELECT id, kind, preview, created_at, last_used_at, pinned,
                       (SELECT COALESCE(SUM(length(data)),0) FROM clip_payloads WHERE clip_id = clips.id),
                       thumbnail, source_bundle_identifier, source_name
                FROM clips \(whereClause)
                ORDER BY \(order) LIMIT ?\(params.count)
                """
            var out: [ClipSummary] = []
            try self.query(sql, params) { s in
                let kindRaw = String(cString: sqlite3_column_text(s, 1))
                guard let kind = ClipKind(rawValue: kindRaw) else {
                    throw ClipStoreError(description: "Unknown clip kind \(kindRaw)")
                }
                out.append(ClipSummary(id: sqlite3_column_int64(s, 0), kind: kind,
                                       preview: String(cString: sqlite3_column_text(s, 2)),
                                       createdAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 3)),
                                       lastUsedAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 4)),
                                       isPinned: sqlite3_column_int64(s, 5) != 0,
                                       byteCount: Int(sqlite3_column_int64(s, 6)),
                                       thumbnail: Self.blob(s, 7), source: Self.source(s, 8, 9)))
            }
            return out
        }
    }

    public func count() throws -> Int {
        try locked {
            var n = 0
            try query("SELECT COUNT(*) FROM clips", []) { n = Int(sqlite3_column_int64($0, 0)) }
            return n
        }
    }

    // MARK: Internals

    private enum Param {
        case int(Int64), double(Double), text(String), blob(Data), null
    }

    static let maxSearchCharacters = 20_000

    static func searchText(for snapshot: PasteboardSnapshot) -> String {
        let text: String
        switch snapshot.kind {
        case .text, .richText:
            if let data = snapshot.payloads["public.utf8-plain-text"] {
                text = String(String(decoding: data, as: UTF8.self).prefix(maxSearchCharacters))
            } else {
                text = snapshot.preview
            }
        case .files:
            if let data = snapshot.payloads[PasteboardSnapshot.fileURLKey] {
                text = String(decoding: data, as: UTF8.self).split(separator: "\n")
                    .map { URL(string: String($0))?.path ?? String($0) }.joined(separator: "\n")
            } else {
                text = snapshot.preview
            }
        case .image:
            text = snapshot.preview
        }
        return text.lowercased()
    }

    private static func blob(_ s: OpaquePointer, _ col: Int32) -> Data? {
        guard sqlite3_column_type(s, col) == SQLITE_BLOB else { return nil }
        let n = Int(sqlite3_column_bytes(s, col))
        guard n > 0, let p = sqlite3_column_blob(s, col) else { return Data() }
        return Data(bytes: p, count: n)
    }

    private static func source(_ s: OpaquePointer, _ bundleColumn: Int32, _ nameColumn: Int32) -> ClipSource? {
        guard sqlite3_column_type(s, bundleColumn) != SQLITE_NULL,
              sqlite3_column_type(s, nameColumn) != SQLITE_NULL else { return nil }
        return ClipSource(bundleIdentifier: String(cString: sqlite3_column_text(s, bundleColumn)),
                          name: String(cString: sqlite3_column_text(s, nameColumn)))
    }

    static func thumbnail(for snapshot: PasteboardSnapshot) -> Data? {
        guard snapshot.kind == .image else { return nil }
        guard let data = snapshot.payloads["public.png"] ?? snapshot.payloads["public.tiff"] ?? snapshot.payloads.values.first
        else { return nil }
        return thumbnail(from: data)
    }

    static func thumbnail(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Fills thumbnails for image rows saved before schema v3.
    private func backfillThumbnails() throws {
        var ids: [Int64] = []
        try query("SELECT id FROM clips WHERE kind = 'image' AND thumbnail IS NULL", []) { ids.append(sqlite3_column_int64($0, 0)) }
        for id in ids {
            guard let item = try fetch(id: id), let thumb = Self.thumbnail(for: item.snapshot) else { continue }
            try run("UPDATE clips SET thumbnail = ?1 WHERE id = ?2", [.blob(thumb), .int(id)])
        }
    }

    /// Deletes the oldest unpinned image clips until their payload total is within the cap. Caller holds the lock.
    @discardableResult
    private func enforceImageCap() throws -> Int {
        var rows: [(id: Int64, bytes: Int)] = []
        try query("""
            SELECT id, (SELECT COALESCE(SUM(length(data)),0) FROM clip_payloads WHERE clip_id = clips.id)
            FROM clips WHERE kind = 'image' AND pinned = 0 ORDER BY last_used_at ASC, id ASC
            """, []) { rows.append((sqlite3_column_int64($0, 0), Int(sqlite3_column_int64($0, 1)))) }
        var total = rows.reduce(0) { $0 + $1.bytes }
        var removed = 0
        for row in rows where total > imageByteCap {
            try run("DELETE FROM clips WHERE id = ?1", [.int(row.id)])
            total -= row.bytes
            removed += 1
        }
        return removed
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { throw ClipStoreError(description: "Database is closed") }
        return try body()
    }

    private func error(_ context: String) -> ClipStoreError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
        return ClipStoreError(description: "\(context): \(message)")
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(err)
            throw ClipStoreError(description: "\(sql): \(message)")
        }
    }

    private func prepare(_ sql: String, _ params: [Param]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw error("prepare")
        }
        for (i, param) in params.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch param {
            case .null: rc = sqlite3_bind_null(stmt, idx)
            case .int(let v): rc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let v): rc = sqlite3_bind_text(stmt, idx, v, -1, sqliteTransient)
            case .blob(let v):
                rc = v.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, idx, raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(v.count), sqliteTransient)
                }
            }
            guard rc == SQLITE_OK else {
                let e = error("bind")
                sqlite3_finalize(stmt)
                throw e
            }
        }
        return stmt
    }

    private func run(_ sql: String, _ params: [Param]) throws {
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error("step") }
    }

    private func query(_ sql: String, _ params: [Param], row: (OpaquePointer) throws -> Void) throws {
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { try row(stmt) } else if rc == SQLITE_DONE { return } else { throw error("step") }
        }
    }

    private func fetch(id: Int64) throws -> ClipItem? {
        var item: (ClipKind, String, String, Double, Double, Bool, ClipSource?)?
        try query("SELECT kind, content_hash, preview, created_at, last_used_at, pinned, source_bundle_identifier, source_name FROM clips WHERE id = ?1", [.int(id)]) { s in
            let kindRaw = String(cString: sqlite3_column_text(s, 0))
            guard let kind = ClipKind(rawValue: kindRaw) else {
                throw ClipStoreError(description: "Unknown clip kind \(kindRaw)")
            }
            item = (kind, String(cString: sqlite3_column_text(s, 1)), String(cString: sqlite3_column_text(s, 2)),
                    sqlite3_column_double(s, 3), sqlite3_column_double(s, 4), sqlite3_column_int64(s, 5) != 0,
                    Self.source(s, 6, 7))
        }
        guard let item else { return nil }
        var payloads: [String: Data] = [:]
        try query("SELECT type, data FROM clip_payloads WHERE clip_id = ?1", [.int(id)]) { s in
            let type = String(cString: sqlite3_column_text(s, 0))
            let n = Int(sqlite3_column_bytes(s, 1))
            if n > 0, let p = sqlite3_column_blob(s, 1) {
                payloads[type] = Data(bytes: p, count: n)
            } else {
                payloads[type] = Data()
            }
        }
        return ClipItem(id: id, kind: item.0, preview: item.2, contentHash: item.1,
                        createdAt: Date(timeIntervalSince1970: item.3),
                        lastUsedAt: Date(timeIntervalSince1970: item.4), payloads: payloads, isPinned: item.5, source: item.6)
    }

    private static let migrations: [[String]] = [
        // 0 -> 1
        [
            """
            CREATE TABLE IF NOT EXISTS clips(
                id INTEGER PRIMARY KEY,
                kind TEXT NOT NULL,
                content_hash TEXT NOT NULL UNIQUE,
                preview TEXT NOT NULL,
                created_at REAL NOT NULL,
                last_used_at REAL NOT NULL
            )
            """,
            "CREATE INDEX IF NOT EXISTS clips_last_used ON clips(last_used_at)",
            """
            CREATE TABLE IF NOT EXISTS clip_payloads(
                clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
                type TEXT NOT NULL,
                data BLOB NOT NULL,
                PRIMARY KEY(clip_id, type)
            )
            """,
        ],
        // 1 -> 2
        [
            "ALTER TABLE clips ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0",
            "ALTER TABLE clips ADD COLUMN search_text TEXT NOT NULL DEFAULT ''",
            "UPDATE clips SET search_text = lower(preview)",
            "CREATE INDEX IF NOT EXISTS clips_pinned_last_used ON clips(pinned, last_used_at)",
        ],
        // 2 -> 3
        [
            "ALTER TABLE clips ADD COLUMN thumbnail BLOB",
        ],
        // 3 -> 4
        [
            "ALTER TABLE clips ADD COLUMN source_bundle_identifier TEXT",
            "ALTER TABLE clips ADD COLUMN source_name TEXT",
            "ALTER TABLE clips ADD COLUMN source_search_text TEXT",
        ],
    ]

    private func migrate() throws {
        var version: Int32 = 0
        try query("PRAGMA user_version", []) { version = sqlite3_column_int($0, 0) }
        guard Int(version) <= Self.migrations.count else {
            throw ClipStoreError(description: "Database schema v\(version) is newer than this app supports")
        }
        for step in Int(version)..<Self.migrations.count {
            try exec("BEGIN IMMEDIATE")
            do {
                for sql in Self.migrations[step] { try exec(sql) }
                try exec("PRAGMA user_version = \(step + 1)")
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }
}
