import Darwin
import Foundation

public struct CacheCandidate: Sendable {
    public let title: String
    public let url: URL
    public let allocatedBytes: Int64
    public let detail: String
    fileprivate let identity: FileIdentity
    fileprivate let scope: CacheScope
}

/// What is saved of a `CacheCandidate`: display fields only. The candidate's file identity and
/// scope are never persisted; `CacheCleanup.restore` rebuilds them from the live file system.
public struct CachedCacheEntry: Sendable, Codable, Equatable {
    public let title: String
    public let url: URL
    public let allocatedBytes: Int64
    public let detail: String

    public init(title: String, url: URL, allocatedBytes: Int64, detail: String) {
        self.title = title
        self.url = url
        self.allocatedBytes = allocatedBytes
        self.detail = detail
    }

    public init(_ candidate: CacheCandidate) {
        self.init(title: candidate.title, url: candidate.url, allocatedBytes: candidate.allocatedBytes, detail: candidate.detail)
    }
}

extension CacheCleanup {
    /// Turns saved rows back into candidates. Each row must still sit directly in one of the current
    /// cache scopes and exist right now; its identity is read from disk again, so a saved file can
    /// never make something outside the scopes look removable. The saved size is display-only.
    public static func restore(_ entries: [CachedCacheEntry]) -> [CacheCandidate] {
        restore(entries, scopes: CacheScope.production(home: FileManager.default.homeDirectoryForCurrentUser))
    }

    static func restore(_ entries: [CachedCacheEntry], scopes: [CacheScope]) -> [CacheCandidate] {
        entries.compactMap { entry in
            let parent = entry.url.deletingLastPathComponent().path
            for scope in scopes where scope.parent.path == parent && scope.isCurrent {
                guard let identity = scope.identity(of: entry.url) else { continue }
                return CacheCandidate(title: scope.title, url: entry.url, allocatedBytes: entry.allocatedBytes,
                                      detail: scope.detail, identity: identity, scope: scope)
            }
            return nil
        }
    }
}

public enum CacheCleanup {
    public static func scan(isCancelled: () -> Bool = { false }) throws -> [CacheCandidate] {
        try scan(scopes: CacheScope.production(home: FileManager.default.homeDirectoryForCurrentUser), isCancelled: isCancelled)
    }

    public static func moveToTrash(_ candidate: CacheCandidate) throws {
        try move(candidate) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    public static func previewBuildOutput(_ url: URL, isCancelled: () -> Bool = { false }) throws -> CacheCandidate {
        try previewBuildOutput(url, home: FileManager.default.homeDirectoryForCurrentUser, isCancelled: isCancelled)
    }

    static func previewBuildOutput(_ url: URL, home: URL, isCancelled: () -> Bool = { false }) throws -> CacheCandidate {
        let homeParts = home.pathComponents
        let relative = url.pathComponents.dropFirst(homeParts.count)
        guard url.pathComponents.starts(with: homeParts), relative.count >= 2,
              let root = relative.first, StorageAdvice.developerRoots.contains(root),
              relative.dropLast().allSatisfy({ !$0.hasPrefix(".") }),
              let entry = StorageAdvice.generated.first(where: { $0.name == url.lastPathComponent }) else {
            throw CacheCleanupError.changedOrOutOfScope
        }
        let scope = try CacheScope(title: "Project build output", detail: entry.rebuild + ".",
                                   parent: url.deletingLastPathComponent(), leafNames: [entry.name],
                                   projectMarkers: entry.markers)
        guard scope.isCurrent, let identity = scope.identity(of: url),
              identity.device == FileIdentity.directory(at: home)?.device else {
            throw CacheCleanupError.changedOrOutOfScope
        }
        try scope.verifyBuildOutput(url)
        guard let bytes = try allocation(of: url, device: identity.device, rejectRepositories: true, isCancelled: isCancelled), bytes > 0 else {
            throw CacheCleanupError.changedOrOutOfScope
        }
        return CacheCandidate(title: scope.title, url: url, allocatedBytes: bytes,
                              detail: scope.detail, identity: identity, scope: scope)
    }

    static func scan(scopes: [CacheScope], isCancelled: () -> Bool = { false }) throws -> [CacheCandidate] {
        var result: [CacheCandidate] = []
        for scope in scopes {
            if isCancelled() { throw CancellationError() }
            guard scope.isCurrent,
                  let entries = try? FileManager.default.contentsOfDirectory(
                    at: scope.parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                  ) else { continue }
            for url in entries {
                if isCancelled() { throw CancellationError() }
                guard let identity = scope.identity(of: url),
                      let bytes = try allocation(of: url, device: identity.device, isCancelled: isCancelled),
                      bytes > 0 else { continue }
                result.append(CacheCandidate(title: scope.title, url: url, allocatedBytes: bytes,
                                             detail: scope.detail, identity: identity, scope: scope))
            }
        }
        return result.sorted {
            $0.allocatedBytes == $1.allocatedBytes ? $0.url.path < $1.url.path : $0.allocatedBytes > $1.allocatedBytes
        }
    }

    static func move(_ candidate: CacheCandidate, trash: (URL) throws -> Void) throws {
        let scope = candidate.scope
        guard scope.isCurrent, scope.identity(of: candidate.url) == candidate.identity,
              try allocation(of: candidate.url, device: candidate.identity.device,
                             rejectRepositories: scope.projectMarkers != nil, isCancelled: { false }) != nil
        else { throw CacheCleanupError.changedOrOutOfScope }
        try scope.verifyBuildOutput(candidate.url)
        guard scope.isCurrent, scope.identity(of: candidate.url) == candidate.identity else {
            throw CacheCleanupError.changedOrOutOfScope
        }
        try trash(candidate.url)
    }

    private static func allocation(of root: URL, device: dev_t, rejectRepositories: Bool = false,
                                   isCancelled: () -> Bool) throws -> Int64? {
        var unreadable = false
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [],
                options: [], errorHandler: { _, _ in unreadable = true; return false }) else { return nil }
        var total: Int64 = 0
        while let url = entries.nextObject() as? URL {
            if isCancelled() { throw CancellationError() }
            if rejectRepositories, url.lastPathComponent.lowercased() == ".git" {
                throw CacheCleanupError.nestedRepository
            }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_uid == getuid() else { return nil }
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK { entries.skipDescendants(); continue }
            guard type == S_IFREG || type == S_IFDIR else { return nil }
            if type == S_IFREG, info.st_blocks > 0 {
                let (bytes, blocksOverflow) = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
                let (sum, totalOverflow) = total.addingReportingOverflow(bytes)
                total = blocksOverflow || totalOverflow ? Int64.max : sum
            }
        }
        if isCancelled() { throw CancellationError() }
        return unreadable ? nil : total
    }
}

struct CacheScope: Sendable {
    let title: String
    let detail: String
    let parent: URL
    let leafNames: Set<String>?
    let projectMarkers: Set<String>?
    private let parentIdentity: FileIdentity

    init(title: String, detail: String, parent: URL, leafNames: Set<String>? = nil, projectMarkers: Set<String>? = nil) throws {
        self.title = title
        self.detail = detail
        self.parent = parent
        self.leafNames = leafNames
        self.projectMarkers = projectMarkers
        guard let identity = FileIdentity.directory(at: self.parent) else { throw CacheCleanupError.changedOrOutOfScope }
        parentIdentity = identity
    }

    var isCurrent: Bool {
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in parent.pathComponents.dropFirst() {
            current.appendPathComponent(component, isDirectory: true)
            var info = stat()
            guard lstat(current.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        }
        return FileIdentity.directory(at: parent) == parentIdentity
    }

    fileprivate func identity(of url: URL) -> FileIdentity? {
        guard url.deletingLastPathComponent().path == parent.path,
              leafNames?.contains(url.lastPathComponent) ?? true,
              let identity = FileIdentity.directory(at: url), identity.device == parentIdentity.device else { return nil }
        return identity
    }

    func verifyBuildOutput(_ url: URL) throws {
        guard let projectMarkers else { return }
        guard projectMarkers.contains(where: { marker in
            var info = stat()
            return lstat(parent.appendingPathComponent(marker).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        }) else { throw CacheCleanupError.projectOutputNotIgnored }
        let path = url.lastPathComponent + "/"
        let ignored = try LocalGit.status(["check-ignore", "--quiet", "--", path], in: parent)
        let tracked = try LocalGit.status(["ls-files", "--error-unmatch", "--", path], in: parent)
        guard ignored == 0 && tracked == 1 else { throw CacheCleanupError.projectOutputNotIgnored }
    }

    static func production(home: URL) -> [CacheScope] {
        guard let homeIdentity = FileIdentity.directory(at: home) else { return [] }
        var scopes: [CacheScope] = []
        func add(_ title: String, _ detail: String, _ path: String, _ leaves: Set<String>? = nil) {
            let folder = home.appendingPathComponent(path, isDirectory: true)
            guard let scope = try? CacheScope(title: title, detail: detail, parent: folder, leafNames: leaves),
                  scope.parentIdentity.device == homeIdentity.device, scope.isCurrent else { return }
            scopes.append(scope)
        }

        add("Xcode Derived Data", "Xcode rebuilds intermediates and indexes.", "Library/Developer/Xcode/DerivedData")
        add("npm cache", "npm redownloads cached packages.", ".npm", ["_cacache"])
        let pipLeaves: Set<String> = ["wheels", "http", "http-v2"]
        add("pip cache", "pip redownloads or rebuilds packages.", "Library/Caches/pip", pipLeaves)
        add("pip cache", "pip redownloads or rebuilds packages.", ".cache/pip", pipLeaves)
        add("Homebrew downloads", "Homebrew redownloads archives.", "Library/Caches/Homebrew", ["downloads"])
        add("Go build cache", "Go recompiles packages on the next build.", "Library/Caches", ["go-build"])
        add("SwiftPM metadata cache", "SwiftPM reloads package metadata and recompiles manifests.",
            "Library/Caches/org.swift.swiftpm", ["manifests", "package-metadata"])
        for profile in ["Default", "codex-browser-app"] {
            add("Codex web cache", "Close Codex first. Web content may take longer to reload.",
                "Library/Caches/Codex/" + profile, ["Cache", "Code Cache", "GPUCache"])
        }

        for (browser, path) in [("Chrome", "Library/Caches/Google/Chrome"),
                                ("Brave", "Library/Caches/BraveSoftware/Brave-Browser")] {
            let root = home.appendingPathComponent(path, isDirectory: true)
            guard let cacheRoot = try? CacheScope(title: browser, detail: "", parent: root),
                  cacheRoot.isCurrent,
                  let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { continue }
            for profile in entries {
                let number = profile.hasPrefix("Profile ") ? profile.dropFirst(8) : ""
                guard profile == "Default" || (!number.isEmpty && number.utf8.allSatisfy({ (48...57).contains($0) })) else { continue }
                add("\(browser) cache", "Close the browser first. Pages may reload more slowly.", path + "/" + profile,
                    ["Cache", "Code Cache", "GPUCache"])
            }
        }
        return scopes
    }
}

fileprivate struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthTime: Int
    let birthNanoseconds: Int

    static func directory(at url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino,
                            birthTime: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec)
    }
}

private enum CacheCleanupError: LocalizedError {
    case changedOrOutOfScope, projectOutputNotIgnored, nestedRepository

    var errorDescription: String? {
        switch self {
        case .changedOrOutOfScope: "The cache changed, could not be fully read, or is outside the approved location. Rescan before retrying."
        case .projectOutputNotIgnored: "The project could not verify this output as ignored and untracked in Git. Its files were kept."
        case .nestedRepository: "The build output contains Git metadata. The folder was kept."
        }
    }
}
