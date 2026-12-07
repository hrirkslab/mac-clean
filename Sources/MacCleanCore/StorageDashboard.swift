import Foundation

public struct VolumeCapacity: Sendable {
    public let totalBytes: Int64
    public let freeBytes: Int64
}

public struct DashboardItem: Sendable, Codable {
    public let name: String
    public let url: URL
    public fileprivate(set) var logicalBytes: Int64
    public fileprivate(set) var allocatedBytes: Int64 = 0
}

public struct DashboardReport: Sendable, Codable {
    public let items: [DashboardItem]
    public let skippedCount: Int
    public let repositoryGroups: [RepositoryGroup]
}

public enum StorageDashboard {
    private static let dataVolume = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)

    public static func capacity() -> VolumeCapacity? {
        guard let values = try? dataVolume.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = values.volumeTotalCapacity, total > 0,
              let free = values.volumeAvailableCapacity, free >= 0 else { return nil }
        return VolumeCapacity(totalBytes: Int64(total), freeBytes: Int64(min(free, total)))
    }

    public static func scan(isCancelled: () -> Bool) throws -> DashboardReport {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let homeOnData = dataVolume.appendingPathComponent(String(home.path.dropFirst()), isDirectory: true)
        let breakdown = try scanVolume(root: dataVolume, home: homeOnData, isCancelled: isCancelled)
        let roots = ["dev", "video-gen", "Documents", "Downloads", "Desktop"].map {
            home.appendingPathComponent($0, isDirectory: true)
        }
        let groups = try RepositoryScanner.scan(roots: roots, isCancelled: isCancelled)
        return DashboardReport(items: breakdown.items, skippedCount: breakdown.skippedCount, repositoryGroups: groups)
    }

    static func scanVolume(root volumeRoot: URL, home homeDirectory: URL, isCancelled: () -> Bool) throws
        -> (items: [DashboardItem], skippedCount: Int) {
        if isCancelled() { throw CancellationError() }
        let root = volumeRoot.standardizedFileURL
        let rootParts = root.pathComponents
        let homeParts = homeDirectory.standardizedFileURL.pathComponents
        let homePath = homeParts.starts(with: rootParts) && homeParts.count > rootParts.count
            ? homeParts.dropFirst(rootParts.count).joined(separator: "/") : nil
        guard let rootDevice = try root.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else { throw CocoaError(.fileReadUnknown) }
        let labels = [
            "dev": "Development projects",
            "video-gen": "Video projects",
            "Downloads": "Downloads",
            "Documents": "Documents",
            "Desktop": "Desktop",
            "Movies": "Movies",
            "Pictures": "Pictures",
            "Music": "Music",
            "Applications": "Personal applications",
            "Library": "Other personal Library files",
            "Library/Application Support": "Application support",
            "Library/Application Support/MobileSync/Backup": "iPhone and iPad backups",
            "Library/Containers": "App containers",
            "Library/Group Containers": "Shared app containers",
            "Library/Developer": "Xcode and developer data",
            "Library/Developer/CoreSimulator": "Simulator devices",
            "Library/Caches": "Personal caches",
            "Library/Caches/Homebrew": "Homebrew cache",
            "Library/Logs": "Personal logs",
            "Library/Containers/com.docker.docker": "Docker data",
            "Library/CloudStorage": "Cloud sync folders",
            ".Trash": "Trash",
            ".cache": "Developer caches",
            ".colima": "Colima disk images",
            ".ollama": "Ollama models and data",
            ".npm": "npm data",
            ".gradle": "Gradle data",
            ".m2": "Maven data",
            ".local/share/containers": "Container storage"
        ]
        let known = homePath.map { home in
            Dictionary(uniqueKeysWithValues: labels.map { path, name in ("\(home)/\(path)", name) })
        } ?? [:]

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey
        ]
        var skipped = 0
        var rootError: (any Error)?
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { url, error in
                if url.path == root.path { rootError = error }
                else { skipped += 1 }
                return true
            }
        ) else { throw CocoaError(.fileReadUnknown) }

        let rootItem = DashboardItem(name: "Other startup disk files", url: root, logicalBytes: 0)
        var ancestors = [(path: "", item: rootItem)]
        var totals: [URL: DashboardItem] = [:]
        while true {
            if isCancelled() { throw CancellationError() }
            let hasNext = autoreleasepool {
                guard let url = enumerator.nextObject() as? URL else { return false }
                let level = enumerator.level
                if ancestors.count > level { ancestors.removeLast(ancestors.count - level) }
                let parent = ancestors.last ?? ("", rootItem)
                guard let values = try? url.resourceValues(forKeys: keys) else {
                    enumerator.skipDescendants()
                    skipped += 1
                    return true
                }
                if values.isSymbolicLink == true { return true }
                if values.isDirectory == true {
                    let name = url.lastPathComponent
                    let path = parent.path.isEmpty ? name : "\(parent.path)/\(name)"
                    let device = try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
                    guard path != "Volumes", rootDevice.isEqual(device) else {
                        enumerator.skipDescendants()
                        skipped += 1
                        return true
                    }
                    let item: DashboardItem
                    if let label = known[path] {
                        item = DashboardItem(name: label, url: url, logicalBytes: 0)
                    } else if path == homePath {
                        item = DashboardItem(name: "Other home files", url: url, logicalBytes: 0)
                    } else if let homePath, parent.path == homePath {
                        item = DashboardItem(name: "Home / \(name)", url: url, logicalBytes: 0)
                    } else if let homePath, parent.path == "\(homePath)/Library" {
                        item = DashboardItem(name: "Library / \(name)", url: url, logicalBytes: 0)
                    } else if level == 1 {
                        item = DashboardItem(name: name, url: url, logicalBytes: 0)
                    } else {
                        item = parent.item
                    }
                    ancestors.append((path, item))
                } else if values.isRegularFile == true, let size = values.fileSize, size > 0 {
                    var item = totals[parent.item.url] ?? parent.item
                    let (sum, overflow) = item.logicalBytes.addingReportingOverflow(Int64(size))
                    item.logicalBytes = overflow ? Int64.max : sum
                    if let allocation = values.totalFileAllocatedSize ?? values.fileAllocatedSize, allocation >= 0 {
                        let (allocated, overflow) = item.allocatedBytes.addingReportingOverflow(Int64(allocation))
                        item.allocatedBytes = overflow ? Int64.max : allocated
                    } else {
                        skipped += 1
                    }
                    totals[item.url] = item
                }
                return true
            }
            if !hasNext { break }
        }
        if let rootError { throw rootError }
        return (totals.values.sorted {
            $0.allocatedBytes == $1.allocatedBytes ? $0.url.path < $1.url.path : $0.allocatedBytes > $1.allocatedBytes
        }, skipped)
    }
}
