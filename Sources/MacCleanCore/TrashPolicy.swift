import Darwin
import Foundation

/// What the generic "Move to Trash…" command may touch, and how it moves things. Items only ever go
/// to the Trash (never deleted), and only from strictly inside the user's home folder.
public enum TrashPolicy {
    /// Standard home folders that may not be trashed themselves (their contents may be).
    static let protectedHomeFolders: Set<String> = [
        "desktop", "documents", "downloads", "library", "movies", "music", "pictures", "public", "applications",
    ]

    public static func isAllowed(url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        refusalReason(url: url, home: home) == nil
    }

    /// Nil when `url` may be trashed, otherwise a short reason for the user. Both the path as given
    /// and the path with every symlink resolved must pass, so a link cannot lead out of home or into
    /// ~/Library.
    public static func refusalReason(url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let homePath = canonicalPath(home)
        let given = lexicalPath(url)
        let resolved = canonicalPath(url)
        let givenHome = lexicalPath(home)
        for (path, base) in [(given, givenHome), (resolved, homePath)] {
            let prefix = base.hasSuffix("/") ? base : base + "/"
            guard path.count > prefix.count, path.hasPrefix(prefix) else {
                return path == base ? "The home folder itself cannot be moved to Trash."
                    : "Only items inside your home folder can be moved to Trash here."
            }
            let parts = path.dropFirst(prefix.count).split(separator: "/").map { $0.lowercased() }
            if parts.first == "library" {
                return parts.count == 1 ? "The Library folder cannot be moved to Trash."
                    : "Items inside your Library folder are managed by apps and cannot be moved to Trash here."
            }
            if parts.count == 1, protectedHomeFolders.contains(parts[0]) {
                return "This standard folder cannot be moved to Trash. Its contents can."
            }
        }
        return nil
    }

    /// The absolute path with `.` and `..` folded. Unlike `standardizedFileURL` it never rewrites
    /// `/private/...`, so paths compare the same whether or not they exist.
    static func lexicalPath(_ url: URL) -> String {
        var parts: [String] = []
        for part in url.path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(String(part))
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The path with every symlink resolved (`realpath`). A path that does not exist yet is resolved
    /// through its deepest existing parent, so results are comparable whether or not it exists.
    static func canonicalPath(_ url: URL) -> String {
        var rest: [String] = []
        var current = lexicalPath(url)
        while true {
            if let real = realpath(current, nil) {
                defer { free(real) }
                let base = String(cString: real)
                return rest.isEmpty ? base : (base == "/" ? "" : base) + "/" + rest.reversed().joined(separator: "/")
            }
            guard current != "/" else { return lexicalPath(url) }
            rest.append((current as NSString).lastPathComponent)
            current = (current as NSString).deletingLastPathComponent
        }
    }

    /// Drops any URL that lies inside another URL of the list, so a folder and its contents are
    /// trashed once.
    public static func topLevel(_ urls: [URL]) -> [URL] {
        let paths = urls.map(lexicalPath)
        return zip(urls, paths).filter { _, path in
            !paths.contains { other in other != path && path.hasPrefix(other.hasSuffix("/") ? other : other + "/") }
        }.map(\.0)
    }

    public struct Report: Sendable {
        /// Items now in the Trash (top-level URLs).
        public var trashed: [URL] = []
        /// Items left alone because they were gone or no longer allowed.
        public var skipped: [String] = []
        /// Items the Trash call failed for.
        public var failures: [String] = []
    }

    /// Re-checks each item (still there, still allowed) right before moving it. `trash` defaults to
    /// `FileManager.trashItem`, which keeps the item recoverable from the Trash.
    public static func moveToTrash(_ urls: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                   trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> Report {
        var report = Report()
        var allowed: [URL] = []
        for url in urls {
            if let reason = refusalReason(url: url, home: home) {
                report.skipped.append("\(url.lastPathComponent): \(reason)")
            } else {
                allowed.append(url)
            }
        }
        for url in topLevel(allowed) {
            let name = url.lastPathComponent
            guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else {
                report.skipped.append("\(name): no longer exists")
                continue
            }
            do {
                try trash(url)
                report.trashed.append(url)
            } catch {
                report.failures.append("\(name): \(error.localizedDescription)")
            }
        }
        return report
    }
}
