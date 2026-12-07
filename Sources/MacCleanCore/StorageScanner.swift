import Foundation

public struct ScanResult: Sendable, Codable {
    public let folder: URL
    public let logicalBytes: Int64
    public let fileCount: Int
    public let skippedCount: Int
    public let entries: [StorageEntry]
    public let largeFiles: [StorageEntry]
}

public struct StorageEntry: Sendable, Codable {
    public let url: URL
    public let logicalBytes: Int64
    public let modifiedAt: Date?
    public let isDirectory: Bool
}

public enum StorageScanner {
    /// Reads logical file sizes without opening file contents or following symbolic links.
    /// Package contents are traversed as ordinary directories so bundle sizes are represented accurately.
    public static func scan(folder: URL, resultLimit: Int = 200, isCancelled: () -> Bool = { false }) throws -> ScanResult {
        let fm = FileManager.default
        let root = folder.standardizedFileURL
        if isCancelled() { throw CancellationError() }
        let rootValues: URLResourceValues
        do {
            rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            throw ScanError.rootUnavailable(root, underlying: error)
        }
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw ScanError.invalidRoot(root)
        }
        let limit = max(0, resultLimit)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        var skipped = 0
        var rootEnumerationError: Error?
        let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { url, error in
            if url.standardizedFileURL.path == root.path {
                rootEnumerationError = error
            } else {
                skipped += 1
            }
            return true
        })
        guard let enumerator else { throw ScanError.enumerationUnavailable(root) }

        var totalBytes: Int64 = 0
        var fileCount = 0
        var entries = TopEntries(limit: limit)
        var largeFiles = TopEntries(limit: limit)
        var currentDirectory: (url: URL, bytes: Int64, modifiedAt: Date?)?

        while let item = enumerator.nextObject() as? URL {
            if isCancelled() { throw CancellationError() }
            let level = enumerator.level
            if level == 1, let directory = currentDirectory {
                entries.insert(StorageEntry(
                    url: directory.url,
                    logicalBytes: directory.bytes,
                    modifiedAt: directory.modifiedAt,
                    isDirectory: true
                ))
                currentDirectory = nil
            }
            let values: URLResourceValues
            do {
                values = try item.resourceValues(forKeys: keySet)
            } catch {
                skipped += 1
                continue
            }

            if values.isSymbolicLink == true {
                skipped += 1
                continue
            }

            if level == 1, values.isDirectory == true {
                currentDirectory = (item, 0, values.contentModificationDate)
                continue
            }

            guard values.isRegularFile == true else {
                if values.isDirectory != true { skipped += 1 }
                continue
            }
            guard let rawSize = values.fileSize else { skipped += 1; continue }
            let size = Int64(rawSize)
            if size < 0 { skipped += 1; continue }
            totalBytes = saturatingAdd(totalBytes, size)
            fileCount += 1
            let entry = StorageEntry(url: item, logicalBytes: size, modifiedAt: values.contentModificationDate, isDirectory: false)
            largeFiles.insert(entry)
            if level == 1 {
                entries.insert(entry)
            } else if var directory = currentDirectory {
                directory.bytes = saturatingAdd(directory.bytes, size)
                currentDirectory = directory
            }
        }

        if isCancelled() { throw CancellationError() }
        if let directory = currentDirectory {
            entries.insert(StorageEntry(url: directory.url, logicalBytes: directory.bytes, modifiedAt: directory.modifiedAt, isDirectory: true))
        }
        if let rootEnumerationError { throw ScanError.rootUnavailable(root, underlying: rootEnumerationError) }
        return ScanResult(
            folder: root,
            logicalBytes: totalBytes,
            fileCount: fileCount,
            skippedCount: skipped,
            entries: entries.sortedEntries,
            largeFiles: largeFiles.sortedEntries
        )
    }
}

private enum ScanError: LocalizedError {
    case rootUnavailable(URL, underlying: any Error)
    case invalidRoot(URL)
    case enumerationUnavailable(URL)

    var errorDescription: String? {
        switch self {
        case .rootUnavailable(let folder, let error):
            "Could not read \(folder.path). \(error.localizedDescription)"
        case .invalidRoot(let folder):
            "Choose a folder instead of \(folder.lastPathComponent)."
        case .enumerationUnavailable(let folder):
            "Could not list the contents of \(folder.path)."
        }
    }
}

private struct TopEntries {
    let limit: Int
    private(set) var heap: [StorageEntry] = []

    var sortedEntries: [StorageEntry] { heap.sorted(by: entryPrecedes) }

    mutating func insert(_ entry: StorageEntry) {
        guard limit > 0 else { return }
        if heap.count < limit {
            heap.append(entry)
            siftUp(heap.count - 1)
        } else if entryPrecedes(entry, heap[0]) {
            heap[0] = entry
            siftDown(0)
        }
    }

    private mutating func siftUp(_ start: Int) {
        var i = start
        while i > 0 {
            let p = (i - 1) / 2
            guard entryPrecedes(heap[p], heap[i]) else { break }
            heap.swapAt(p, i)
            i = p
        }
    }

    private mutating func siftDown(_ start: Int) {
        var i = start
        while true {
            let left = i * 2 + 1
            guard left < heap.count else { return }
            let right = left + 1
            var smaller = left
            if right < heap.count && entryPrecedes(heap[left], heap[right]) { smaller = right }
            guard entryPrecedes(heap[i], heap[smaller]) else { return }
            heap.swapAt(i, smaller)
            i = smaller
        }
    }
}

private func entryPrecedes(_ lhs: StorageEntry, _ rhs: StorageEntry) -> Bool {
    lhs.logicalBytes == rhs.logicalBytes ? lhs.url.path < rhs.url.path : lhs.logicalBytes > rhs.logicalBytes
}

private func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? Int64.max : sum
}
