import AppKit
import Foundation
import SQLite3
import Testing
@testable import ClipboardCore

final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { value = start }
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock() }
}

private func withStore(_ body: (ClipStore, ClockBox, URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "ClipStoreTests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "sub/history.sqlite")
    let clock = ClockBox()
    let store = try ClipStore(url: url, now: { clock.now })
    try body(store, clock, url)
}

private func text(_ s: String) -> PasteboardSnapshot {
    PasteboardSnapshot(kind: .text, preview: s, payloads: ["public.utf8-plain-text": Data(s.utf8)])
}

private func countRows(_ url: URL, table: String) -> Int {
    var db: OpaquePointer?
    guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(stmt) }
    return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : -1
}

struct ClipStoreTests {
    @Test func saveAndRecentOrdering() throws {
        try withStore { store, clock, _ in
            try store.save(text("a")); clock.advance(1)
            try store.save(text("b")); clock.advance(1)
            try store.save(text("c"))
            #expect(try store.recent().map(\.preview) == ["c", "b", "a"])
            #expect(try store.recent(limit: 2).count == 2)
        }
    }

    @Test func duplicateBumpsAndKeepsCount() throws {
        try withStore { store, clock, _ in
            let first = try store.save(text("a")); clock.advance(1)
            try store.save(text("b")); clock.advance(10)
            let again = try store.save(text("a"))
            #expect(again.id == first.id)
            #expect(again.lastUsedAt > first.lastUsedAt)
            #expect(again.createdAt == first.createdAt)
            #expect(try store.count() == 2)
            #expect(try store.recent().first?.id == first.id)
        }
    }

    @Test func duplicateUpdatesKnownSourceAndNilRetainsIt() throws {
        try withStore { store, clock, _ in
            let firstSource = ClipSource(bundleIdentifier: "com.example.editor", name: "Editor")
            let secondSource = ClipSource(bundleIdentifier: "com.example.browser", name: "Browser")
            let first = try store.save(text("same"), source: firstSource)
            #expect(first.source == firstSource)
            clock.advance(1)
            let updated = try store.save(text("same"), source: secondSource)
            #expect(updated.id == first.id)
            #expect(updated.source == secondSource)
            let unknown = try store.save(text("same"))
            #expect(unknown.source == secondSource)
            try store.markUsed(id: first.id)
            #expect(try store.item(id: first.id)?.source == secondSource)
            #expect(try store.summaries().first?.source == secondSource)
        }
    }

    @Test func payloadsRoundTrip() throws {
        try withStore { store, _, _ in
            let snap = PasteboardSnapshot(kind: .richText, preview: "hi", payloads: [
                "public.rtf": Data([0, 1, 2, 255]), "public.utf8-plain-text": Data("hi".utf8), "empty": Data(),
            ])
            let saved = try store.save(snap)
            let loaded = try #require(try store.item(id: saved.id))
            #expect(loaded.payloads == snap.payloads)
            #expect(loaded.snapshot == snap)
            #expect(loaded.kind == .richText)
            #expect(try store.item(id: 9999) == nil)
        }
    }

    @Test func purgeByAgeBoundary() throws {
        try withStore { store, clock, _ in
            let old = try store.save(text("old"))
            clock.advance(ClipStore.retention + 1)   // old is now 1 s past retention
            try withExtraClock(store, clock)          // young ends up 1 s inside retention
            #expect(try store.purge() == 1)
            #expect(try store.item(id: old.id) == nil)
            #expect(try store.recent().map(\.preview) == ["young"])
        }
    }

    @Test func disablingAgeExpirationKeepsOldItemsUntilAnAgeIsConfigured() throws {
        try withStore { store, clock, _ in
            let old = try store.save(text("old"))
            let pinned = try store.save(text("pinned"))
            try store.setPinned(id: pinned.id, true)
            let week: TimeInterval = 7 * 86_400
            clock.advance(week + 1)

            #expect(try store.purge(olderThan: nil) == 0)
            #expect(try store.item(id: old.id) != nil)
            #expect(try store.purge(olderThan: week) == 1)
            #expect(try store.item(id: old.id) == nil)
            #expect(try store.item(id: pinned.id) != nil)
        }
    }

    // Saves "young" such that it is exactly retention - 1 s old after the next advance.
    private func withExtraClock(_ store: ClipStore, _ clock: ClockBox) throws {
        clock.advance(-(ClipStore.retention - 1)) // rewind so young is stamped in the past
        try store.save(text("young"))
        clock.advance(ClipStore.retention - 1)
    }

    @Test func capKeepsNewest() throws {
        try withStore { store, clock, _ in
            for i in 0..<(ClipStore.maxItems + 3) {
                try store.save(text("item \(i)")); clock.advance(1)
            }
            #expect(try store.count() == ClipStore.maxItems + 3)
            #expect(try store.purge() == 3)
            #expect(try store.count() == ClipStore.maxItems)
            let previews = Set(try store.recent(limit: 1000).map(\.preview))
            #expect(!previews.contains("item 0"))
            #expect(!previews.contains("item 2"))
            #expect(previews.contains("item 3"))
        }
    }

    @Test func deleteCascadesPayloads() throws {
        try withStore { store, _, url in
            let a = try store.save(PasteboardSnapshot(kind: .richText, preview: "a", payloads: ["x": Data([1]), "y": Data([2])]))
            try store.save(text("b"))
            #expect(countRows(url, table: "clip_payloads") == 3)
            try store.delete(id: a.id)
            #expect(countRows(url, table: "clip_payloads") == 1)
            #expect(try store.count() == 1)
        }
    }

    @Test func clearAllAndMarkUsed() throws {
        try withStore { store, clock, url in
            let a = try store.save(text("a")); clock.advance(1)
            try store.save(text("b")); clock.advance(1)
            try store.markUsed(id: a.id)
            #expect(try store.recent().first?.id == a.id)
            try store.clearAll()
            #expect(try store.count() == 0)
            #expect(countRows(url, table: "clip_payloads") == 0)
        }
    }

    @Test func reopenKeepsData() throws {
        try withStore { store, clock, url in
            try store.save(text("persist"))
            let reopened = try ClipStore(url: url, now: { clock.now })
            #expect(try reopened.recent().map(\.preview) == ["persist"])
        }
    }

    // MARK: v2: migration, search, pinning, summaries

    @Test func migratesV1InPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ClipStoreTests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "v1.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let ddl = """
            CREATE TABLE clips(id INTEGER PRIMARY KEY, kind TEXT NOT NULL, content_hash TEXT NOT NULL UNIQUE,
                preview TEXT NOT NULL, created_at REAL NOT NULL, last_used_at REAL NOT NULL);
            CREATE INDEX clips_last_used ON clips(last_used_at);
            CREATE TABLE clip_payloads(clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
                type TEXT NOT NULL, data BLOB NOT NULL, PRIMARY KEY(clip_id, type));
            INSERT INTO clips VALUES(1, 'text', 'abc', 'Hello Legacy Clip', 100, 200);
            INSERT INTO clip_payloads VALUES(1, 'public.utf8-plain-text', x'48656c6c6f');
            PRAGMA user_version = 1;
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let store = try ClipStore(url: url, now: { Date(timeIntervalSince1970: 300) })
        let items = try store.recent()
        #expect(items.count == 1)
        #expect(items.first?.preview == "Hello Legacy Clip")
        #expect(items.first?.isPinned == false)
        #expect(items.first?.payloads["public.utf8-plain-text"] == Data("Hello".utf8))
        #expect(try store.summaries(matching: "legacy").map(\.id) == [1])
        #expect(try store.summaries(matching: "legacy").first?.byteCount == 5)

        var check: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &check, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(check) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(check, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(stmt, 0) == 4)
        #expect(items.first?.source == nil)
    }

    @Test func freshDatabaseIsV4() throws {
        try withStore { _, _, url in
            var db: OpaquePointer?
            #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            #expect(sqlite3_step(stmt) == SQLITE_ROW)
            #expect(sqlite3_column_int(stmt, 0) == 4)
        }
    }

    @Test func searchBehaviour() throws {
        try withStore { store, clock, _ in
            let long = String(repeating: "x", count: 300) + " NeedleInTheHaystack"
            try store.save(text(long)); clock.advance(1)
            try store.save(text("100% sure")); clock.advance(1)
            try store.save(text("snake_case")); clock.advance(1)
            try store.save(text("snakeXcase 1000")); clock.advance(1)
            try store.save(PasteboardSnapshot(kind: .richText, preview: "Rich Words", payloads: [
                "public.utf8-plain-text": Data("Rich Words".utf8), "public.rtf": Data([1])])); clock.advance(1)
            try store.save(PasteboardSnapshot(kind: .files, preview: "report.pdf", payloads: [
                "public.file-url": Data("file:///tmp/Docs/Report.pdf".utf8)])); clock.advance(1)

            #expect(try store.summaries().count == 6)
            #expect(try store.summaries(matching: "").count == 6)
            // case-insensitive, and beyond the 200-char preview
            #expect(try store.summaries(matching: "needleinthehaystack").count == 1)
            #expect(try store.summaries(matching: "NEEDLEINTHEHAYSTACK").count == 1)
            // wildcards are literal
            #expect(try store.summaries(matching: "%").map(\.preview) == ["100% sure"])
            #expect(try store.summaries(matching: "e_c").map(\.preview) == ["snake_case"])
            #expect(try store.summaries(matching: "\\").isEmpty)
            // file paths searchable
            #expect(try store.summaries(matching: "/tmp/docs/report").count == 1)
            // kinds
            #expect(try store.summaries(kinds: [.files]).count == 1)
            #expect(try store.summaries(kinds: [.text, .richText]).count == 5)
            #expect(try store.summaries(kinds: [.richText]).map(\.preview) == ["Rich Words"])
            #expect(try store.summaries(matching: "words", kinds: [.text]).isEmpty)
            #expect(try store.summaries(limit: 2).count == 2)
        }
    }

    @Test func searchMatchesSourceNameAndBundleIdentifierWithLiteralWildcards() throws {
        try withStore { store, _, _ in
            let source = ClipSource(bundleIdentifier: "com.example.notes_%app", name: "Éditeur Notes")
            let saved = try store.save(text("payload only"), source: source)
            #expect(try store.summaries(matching: "éditeur notes").map(\.id) == [saved.id])
            #expect(try store.summaries(matching: "EXAMPLE.NOTES_%APP").map(\.id) == [saved.id])
            #expect(try store.summaries(matching: "notesX%app").isEmpty)
        }
    }

    @Test func searchOrdersPinnedFirst() throws {
        try withStore { store, clock, _ in
            let a = try store.save(text("note a")); clock.advance(1)
            try store.save(text("note b")); clock.advance(1)
            try store.save(text("note c"))
            try store.setPinned(id: a.id, true)
            let found = try store.summaries(matching: "note")
            #expect(found.map(\.preview) == ["note a", "note c", "note b"])
            #expect(found.map(\.isPinned) == [true, false, false])
        }
    }

    @Test func pinnedOnlyListsPinnedInStableOrder() throws {
        try withStore { store, clock, _ in
            let a = try store.save(text("a")); clock.advance(1)
            try store.save(text("b")); clock.advance(1)
            let c = try store.save(text("c"))
            try store.setPinned(id: a.id, true)
            try store.setPinned(id: c.id, true)
            clock.advance(1)
            try store.markUsed(id: a.id)
            #expect(try store.summaries(pinnedOnly: true).map(\.preview) == ["a", "c"])
            #expect(try store.summaries(pinnedFirst: false).map(\.preview) == ["a", "c", "b"])
            clock.advance(1)
            try store.markUsed(id: try #require(try store.summaries(matching: "b").first).id)
            #expect(try store.summaries(pinnedFirst: false).map(\.preview) == ["b", "a", "c"])
            #expect(try store.summaries().map(\.preview) == ["a", "c", "b"])
            #expect(try store.summaries(pinnedOnly: true, limit: 1).map(\.preview) == ["a"])
        }
    }

    @Test func pinnedFirstInRecentAndSurvivesPurge() throws {
        try withStore { store, clock, _ in
            let old = try store.save(text("old pinned")); clock.advance(1)
            let gone = try store.save(text("old unpinned")); clock.advance(1)
            try store.setPinned(id: old.id, true)
            #expect(try store.recent().map(\.preview) == ["old pinned", "old unpinned"])
            #expect(try store.item(id: old.id)?.isPinned == true)
            clock.advance(30 * 86_400)
            try store.save(text("fresh"))
            #expect(try store.purge() == 1)
            #expect(try store.item(id: gone.id) == nil)
            #expect(try store.item(id: old.id) != nil)
            try store.setPinned(id: old.id, false)
            #expect(try store.item(id: old.id)?.isPinned == false)
        }
    }

    @Test func capIgnoresPinned() throws {
        try withStore { store, clock, _ in
            for i in 0..<2 {
                let p = try store.save(text("pinned \(i)")); clock.advance(1)
                try store.setPinned(id: p.id, true)
            }
            for i in 0..<(ClipStore.maxItems + 3) {
                try store.save(text("item \(i)")); clock.advance(1)
            }
            #expect(try store.purge() == 3)
            #expect(try store.count() == ClipStore.maxItems + 2)
            #expect(try store.recent(limit: 2).map(\.isPinned) == [true, true])
        }
    }

    @Test func clearAllKeepsPinnedByDefault() throws {
        try withStore { store, clock, url in
            let p = try store.save(PasteboardSnapshot(kind: .text, preview: "keep", payloads: ["x": Data([1])])); clock.advance(1)
            try store.save(text("drop"))
            try store.setPinned(id: p.id, true)
            try store.clearAll()
            #expect(try store.recent().map(\.preview) == ["keep"])
            #expect(countRows(url, table: "clip_payloads") == 1)
            try store.clearAll(keepPinned: false)
            #expect(try store.count() == 0)
            #expect(countRows(url, table: "clip_payloads") == 0)
        }
    }

    @Test func duplicateSaveKeepsPin() throws {
        try withStore { store, clock, _ in
            let a = try store.save(text("a")); clock.advance(1)
            try store.setPinned(id: a.id, true)
            let again = try store.save(text("a"))
            #expect(again.id == a.id)
            #expect(again.isPinned)
        }
    }

    @Test func summaryByteCountSumsPayloads() throws {
        try withStore { store, _, _ in
            try store.save(PasteboardSnapshot(kind: .richText, preview: "r", payloads: [
                "public.rtf": Data(repeating: 7, count: 100), "public.utf8-plain-text": Data("r".utf8), "empty": Data(),
            ]))
            try store.save(PasteboardSnapshot(kind: .image, preview: "Image", payloads: [:]))
            let all = try store.summaries()
            #expect(all.first { $0.preview == "r" }?.byteCount == 101)
            #expect(all.first { $0.preview == "Image" }?.byteCount == 0)
        }
    }

    // MARK: v3: thumbnails and image cap

    private func pngData(width: Int, height: Int, fill: UInt8 = 0) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        if let p = rep.bitmapData { for i in 0..<(rep.bytesPerRow * height) { p[i] = fill &+ UInt8(truncatingIfNeeded: i) } }
        return rep.representation(using: .png, properties: [:])!
    }

    private func image(_ data: Data, preview: String = "Image") -> PasteboardSnapshot {
        PasteboardSnapshot(kind: .image, preview: preview, payloads: ["public.png": data])
    }

    private func pixelSize(_ data: Data) -> (Int, Int)? {
        guard let rep = NSBitmapImageRep(data: data) else { return nil }
        return (rep.pixelsWide, rep.pixelsHigh)
    }

    @Test func thumbnailGeneratedOnSave() throws {
        try withStore { store, _, _ in
            let img = try store.save(image(pngData(width: 400, height: 200)))
            try store.save(text("plain"))
            let all = try store.summaries()
            let thumb = try #require(all.first { $0.id == img.id }?.thumbnail)
            let size = try #require(pixelSize(thumb))
            #expect(max(size.0, size.1) <= 96)
            #expect(size.0 > size.1)
            #expect(all.first { $0.kind == .text }?.thumbnail == nil)
            #expect(try store.summaries().map(\.id) == (try store.recent().map(\.id)))
        }
    }

    @Test func migratesV2AndBackfillsThumbnail() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ClipStoreTests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "v2.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let ddl = """
            CREATE TABLE clips(id INTEGER PRIMARY KEY, kind TEXT NOT NULL, content_hash TEXT NOT NULL UNIQUE,
                preview TEXT NOT NULL, created_at REAL NOT NULL, last_used_at REAL NOT NULL,
                pinned INTEGER NOT NULL DEFAULT 0, search_text TEXT NOT NULL DEFAULT '');
            CREATE TABLE clip_payloads(clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
                type TEXT NOT NULL, data BLOB NOT NULL, PRIMARY KEY(clip_id, type));
            INSERT INTO clips VALUES(1, 'image', 'h1', 'Image', 100, 200, 0, 'image');
            PRAGMA user_version = 2;
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)
        let png = pngData(width: 300, height: 300)
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO clip_payloads VALUES(1, 'public.png', ?1)", -1, &stmt, nil) == SQLITE_OK)
        _ = png.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(png.count), nil) }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
        sqlite3_close(db)

        let store = try ClipStore(url: url)
        let s = try #require(try store.summaries().first)
        let thumb = try #require(s.thumbnail)
        let size = try #require(pixelSize(thumb))
        #expect(max(size.0, size.1) <= 96)
        #expect(s.byteCount == png.count)
    }

    @Test func imageCapEvictsOldestUnpinnedImagesOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ClipStoreTests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox()
        let blob = { (n: UInt8) in Data(repeating: n, count: 1_000) }
        let store = try ClipStore(url: dir.appending(path: "h.sqlite"), now: { clock.now }, maxImageBytes: 2_500)
        let pinned = try store.save(image(blob(1), preview: "pinned")); clock.advance(1)
        try store.setPinned(id: pinned.id, true)
        let t = try store.save(text("keep me")); clock.advance(1)
        let i2 = try store.save(image(blob(2), preview: "i2")); clock.advance(1)
        let i3 = try store.save(image(blob(3), preview: "i3")); clock.advance(1)
        #expect(try store.count() == 4)   // unpinned images: 2000 <= 2500
        let i4 = try store.save(image(blob(4), preview: "i4"))   // 3000 > 2500: evict i2
        #expect(try store.item(id: i2.id) == nil)
        #expect(try store.item(id: i3.id) != nil)
        #expect(try store.item(id: i4.id) != nil)
        #expect(try store.item(id: pinned.id) != nil)
        #expect(try store.item(id: t.id) != nil)
        clock.advance(1)
        try store.save(image(blob(5), preview: "i5"))
        #expect(try store.purge() == 0)
        #expect(try store.item(id: i3.id) == nil)
        #expect(try store.item(id: pinned.id) != nil)
        #expect(try store.item(id: t.id) != nil)
    }

    @Test func hashIsStableAndTypeSensitive() {
        #expect(text("a").contentHash == text("a").contentHash)
        #expect(text("a").contentHash != text("b").contentHash)
        #expect(text("a").contentHash.count == 64)
    }
}

@MainActor
struct PasteboardSnapshotTests {
    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("ClipboardCoreTests-\(UUID())"))
    }

    @Test func plainTextRoundTrip() throws {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("hello\n   world", forType: .string)
        let snap = try #require(PasteboardSnapshot.capture(from: pb))
        #expect(snap.kind == .text)
        #expect(snap.preview == "hello world")
        let pb2 = makePasteboard(); defer { pb2.releaseGlobally() }
        snap.write(to: pb2)
        #expect(pb2.string(forType: .string) == "hello\n   world")
    }

    @Test func whitespaceOnlyIsSkipped() {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("  \n ", forType: .string)
        #expect(PasteboardSnapshot.capture(from: pb) == nil)
    }

    @Test func richTextRoundTrip() throws {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        let attr = NSAttributedString(string: "bold", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])
        let rtf = try #require(attr.rtf(from: NSRange(location: 0, length: attr.length)))
        pb.clearContents()
        pb.setData(rtf, forType: .rtf); pb.setString("bold", forType: .string)
        let snap = try #require(PasteboardSnapshot.capture(from: pb))
        #expect(snap.kind == .richText)
        #expect(snap.payloads.count == 2)
        let pb2 = makePasteboard(); defer { pb2.releaseGlobally() }
        snap.write(to: pb2)
        #expect(pb2.data(forType: .rtf) == rtf)
        #expect(pb2.string(forType: .string) == "bold")

        let plain = try #require(snap.plainText)
        #expect(plain.kind == .text)
        #expect(plain.payloads.keys.sorted() == [NSPasteboard.PasteboardType.string.rawValue])
        let pb3 = makePasteboard(); defer { pb3.releaseGlobally() }
        plain.write(to: pb3)
        #expect(pb3.data(forType: .rtf) == nil)
        #expect(pb3.string(forType: .string) == "bold")
        #expect(PasteboardSnapshot(kind: .image, preview: "Image", payloads: ["public.png": Data([1])]).plainText == nil)
    }

    @Test func htmlFromBrowserKeepsFormatting() throws {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        let html = Data("<b>bold</b> text".utf8)
        pb.clearContents()
        pb.setData(html, forType: .html); pb.setString("bold text", forType: .string)
        let snap = try #require(PasteboardSnapshot.capture(from: pb))
        #expect(snap.kind == .richText)
        let pb2 = makePasteboard(); defer { pb2.releaseGlobally() }
        snap.write(to: pb2)
        #expect(pb2.data(forType: .html) == html)
        #expect(pb2.string(forType: .string) == "bold text")
        #expect(snap.plainText?.payloads.keys.sorted() == [NSPasteboard.PasteboardType.string.rawValue])
    }

    @Test func formattedTextWinsOverPictureOfIt() throws {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        pb.clearContents()
        pb.setData(png, forType: .png)
        pb.setData(Data("<td>42</td>".utf8), forType: .html)
        pb.setString("42", forType: .string)
        let snap = try #require(PasteboardSnapshot.capture(from: pb))
        #expect(snap.kind == .richText)
        #expect(snap.payloads[NSPasteboard.PasteboardType.png.rawValue] == nil)
    }

    @Test func pngImageRoundTrip() throws {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        pb.clearContents(); pb.setData(png, forType: .png)
        let snap = try #require(PasteboardSnapshot.capture(from: pb))
        #expect(snap.kind == .image)
        #expect(snap.preview == "Image 12×8")
        let pb2 = makePasteboard(); defer { pb2.releaseGlobally() }
        snap.write(to: pb2)
        #expect(pb2.data(forType: .png) == png)
    }

    @Test func fileURLsRoundTrip() throws {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        let urls = [URL(filePath: "/tmp/a.txt"), URL(filePath: "/tmp/b c.png")]
        pb.clearContents(); pb.writeObjects(urls.map { $0 as NSURL })
        let snap = try #require(PasteboardSnapshot.capture(from: pb))
        #expect(snap.kind == .files)
        #expect(snap.preview == "a.txt, b c.png")
        let pb2 = makePasteboard(); defer { pb2.releaseGlobally() }
        snap.write(to: pb2)
        let read = pb2.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        #expect(read?.map(\.path) == urls.map(\.path))
    }

    @Test func concealedMarkerIsSkipped() {
        let pb = makePasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("secret", forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        #expect(PasteboardSnapshot.capture(from: pb) == nil)
    }
}
