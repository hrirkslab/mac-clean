import CoreServices
import Foundation

public struct StorageAdviceItem: Sendable, Codable {
    public enum Kind: String, Sendable, Codable { case archive, keepLocal, developer, application }
    public let kind: Kind
    public let url: URL
    public let allocatedBytes: Int64?
    public let detail: String
    fileprivate var activity: Date? = nil
    public var isBuildOutput: Bool {
        kind == .developer && StorageAdvice.generated.contains { $0.name == url.lastPathComponent }
    }
}

public enum StorageAdvice {
    private static let minimumSize: Int64 = 250 * 1_024 * 1_024
    private static let ageThreshold: TimeInterval = 90 * 86_400
    static let developerRoots = ["dev", "source", "video-gen"]
    private static let cacheNames = ["Codex", "claude-cli-nodejs", "org.swift.swiftpm", "go-build"]
    static let generated: [(name: String, markers: Set<String>, rebuild: String)] = [
        (".build", ["Package.swift"], "SwiftPM rebuilds compiled products"),
        ("node_modules", ["package.json"], "Reinstall with the project's package manager"),
        (".next", ["package.json"], "Rebuild with the project's package scripts"),
        ("target", ["Cargo.toml", "pom.xml", "build.gradle", "build.gradle.kts"], "Rebuild from the project sources"),
    ]
    static let projectMarkers = Set(generated.flatMap(\.markers)).union([".git", "pyproject.toml", "go.mod", "Gemfile"])
    private static let excludedDirectories: Set<String> = [".git", ".claude", ".codex", "node_modules", ".build", "target", ".next", "Library"]
    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .isUbiquitousItemKey, .volumeIsLocalKey,
        .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey
    ]

    public static func scan(runningApplications: Set<String> = [], isCancelled: () -> Bool) throws -> [StorageAdviceItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return try scan(home: home, systemApplications: URL(fileURLWithPath: "/Applications", isDirectory: true),
                        now: Date(), runningApplications: runningApplications, lastUsed: spotlightLastUsed,
                        isCancelled: isCancelled)
    }

    static func scan(home: URL, systemApplications: URL, now: Date, runningApplications: Set<String>,
                     lastUsed: (URL) -> Date?, isCancelled: () -> Bool) throws -> [StorageAdviceItem] {
        var result: [StorageAdviceItem] = []
        for name in ["Downloads", "Movies", "Documents", "video-gen"] {
            let videoProjects = name == "video-gen"
            try walk(home.appendingPathComponent(name, isDirectory: true), depth: videoProjects ? 7 : 10,
                     limit: videoProjects ? 5_000 : 20_000, isCancelled: isCancelled) { directory, children in
                if videoProjects {
                    if NetworkArchive.exportFolders.isDisjoint(with: directory.pathComponents) { return true }
                } else if !projectMarkers.isDisjoint(with: children.map(\.lastPathComponent)) {
                    return false
                }
                for file in children {
                    if isCancelled() { throw CancellationError() }
                    guard let values = metadata(file), values.isRegularFile == true,
                          let size = values.fileSize, Int64(size) >= minimumSize,
                          NetworkArchive.isEligibleSource(file, home: home) else { continue }
                    let used = lastUsed(file)
                    let modified = values.contentModificationDate
                    let times = [used, modified].compactMap { $0 }
                    let old = !times.isEmpty && times.allSatisfy { now.timeIntervalSince($0) >= ageThreshold }
                    let reason: String
                    if let used {
                        reason = "Last opened \(relative(used, from: now)). Modified \(modified.map { relative($0, from: now) } ?? "at an unknown date")."
                    } else if let modified {
                        reason = "Modified \(relative(modified, from: now)). Last opened is unknown; suggestion uses modification date only."
                    } else {
                        reason = "Last opened and modification dates are unknown."
                    }
                    result.append(StorageAdviceItem(kind: old ? .archive : .keepLocal, url: file,
                                                    allocatedBytes: allocated(values), detail: reason))
                }
                return true
            }
        }

        for root in [systemApplications, home.appendingPathComponent("Applications", isDirectory: true)] {
            try walk(root, depth: 2, limit: 500, isCancelled: isCancelled) { _, children in
                for app in children where app.pathExtension.lowercased() == "app" {
                    if isCancelled() { throw CancellationError() }
                    guard metadata(app)?.isDirectory == true else { continue }
                    let observed = lastUsed(app)
                    let running = runningApplications.contains(app.path)
                    let detail: String
                    if running {
                        detail = "Running now. Keep available locally."
                    } else if let observed {
                        detail = "Spotlight reports last opened \(relative(observed, from: now))."
                    } else {
                        detail = "Last opened is unknown."
                    }
                    result.append(StorageAdviceItem(kind: .application, url: app, allocatedBytes: nil,
                                                    detail: detail, activity: running ? now : observed))
                }
                return true
            }
        }

        for name in developerRoots {
            try walk(home.appendingPathComponent(name, isDirectory: true), depth: 8, limit: 15_000, isCancelled: isCancelled) { project, children in
                let names = Set(children.map(\.lastPathComponent))
                for (name, markers, detail) in generated where names.contains(name) && !markers.isDisjoint(with: names) {
                    let output = project.appendingPathComponent(name, isDirectory: true)
                    guard metadata(output)?.isDirectory == true else { continue }
                    result.append(StorageAdviceItem(kind: .developer, url: output,
                        allocatedBytes: try directoryBytes(output, isCancelled: isCancelled), detail: detail + ". Review only."))
                }
                return true
            }
        }
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        for name in cacheNames {
            let url = caches.appendingPathComponent(name, isDirectory: true)
            guard metadata(url)?.isDirectory == true else { continue }
            result.append(StorageAdviceItem(kind: .developer, url: url, allocatedBytes: try directoryBytes(url, isCancelled: isCancelled),
                                            detail: "Tool cache. Review disk usage separately from history and settings."))
        }

        let kinds: [StorageAdviceItem.Kind] = [.archive, .keepLocal, .developer, .application]
        return kinds.flatMap { kind in
            result.filter { $0.kind == kind }.sorted {
                if $0.activity != $1.activity { return ($0.activity ?? .distantPast) > ($1.activity ?? .distantPast) }
                if $0.allocatedBytes != $1.allocatedBytes { return ($0.allocatedBytes ?? -1) > ($1.allocatedBytes ?? -1) }
                return $0.url.path < $1.url.path
            }.prefix(300)
        }
    }

    private static func walk(_ root: URL, depth: Int, limit: Int, isCancelled: () -> Bool,
                             visit: (URL, [URL]) throws -> Bool) throws {
        guard metadata(root)?.isDirectory == true else { return }
        var pending: [(URL, Int)] = [(root, 0)]
        var processed = 0
        while let (folder, level) = pending.popLast(), processed < limit {
            if isCancelled() { throw CancellationError() }
            processed += 1
            guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)),
                  try visit(folder, entries), level < depth else { continue }
            for child in entries where !child.lastPathComponent.hasPrefix(".") && !excludedDirectories.contains(child.lastPathComponent) {
                guard let values = metadata(child), values.isDirectory == true,
                      values.isPackage != true, child.pathExtension.lowercased() != "app" else { continue }
                pending.append((child, level + 1))
            }
        }
    }

    private static func directoryBytes(_ folder: URL, isCancelled: () -> Bool) throws -> Int64? {
        var incomplete = false
        guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                options: [], errorHandler: { _, _ in incomplete = true; return false }) else { return nil }
        var total: Int64 = 0
        var visited = 0
        for case let url as URL in entries {
            if isCancelled() { throw CancellationError() }
            visited += 1
            if visited > 100_000 { return nil }
            guard let values = metadata(url) else {
                entries.skipDescendants()
                continue
            }
            if values.isRegularFile == true, let size = allocated(values) {
                let (sum, overflow) = total.addingReportingOverflow(size)
                total = overflow ? Int64.max : sum
            }
        }
        return incomplete ? nil : total
    }

    private static func metadata(_ url: URL) -> URLResourceValues? {
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isSymbolicLink != true, values.isUbiquitousItem != true, values.volumeIsLocal == true
        else { return nil }
        return values
    }

    private static func allocated(_ values: URLResourceValues) -> Int64? {
        (values.totalFileAllocatedSize ?? values.fileAllocatedSize).map(Int64.init)
    }

    private static func spotlightLastUsed(_ url: URL) -> Date? {
        guard let item = MDItemCreate(kCFAllocatorDefault, url.path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    private static func relative(_ date: Date, from now: Date) -> String {
        let days = max(0, Int(now.timeIntervalSince(date) / 86_400))
        return days == 0 ? "today" : "\(days) days ago"
    }
}
