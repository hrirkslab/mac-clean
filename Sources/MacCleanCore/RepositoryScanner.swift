import Foundation

public struct RepositoryGroup: Sendable, Codable {
    /// A credential-free, normalized identity for the repository's origin.
    public let remote: String
    public let locations: [URL]
}

/// Finds local Git checkouts with a shared origin. This scanner only reads local
/// directory entries and `.git/config`; it never invokes Git or accesses a remote.
public enum RepositoryScanner {
    private static let ignoredDirectories: Set<String> = [
        ".cache", ".npm", ".yarn", ".pnpm-store", ".cargo", ".rustup",
        ".gradle", ".m2", ".terraform", "node_modules", "vendor", "Pods",
        "build", "DerivedData", "dist", "target", "Library", ".Trash",
    ]
    private static let maximumDepth = 12
    private static let maximumConfigBytes = 256 * 1024
    private static let maximumDirectories = 100_000

    public static func scan(roots: [URL], isCancelled: () -> Bool) throws -> [RepositoryGroup] {
        let fm = FileManager.default
        var pending: [(URL, Int)] = roots.reversed().map { ($0.standardizedFileURL, 0) }
        var visited = Set<String>()
        var inspected = 0
        var byRemote: [String: (label: String, locations: [URL])] = [:]

        while inspected < maximumDirectories, let (directory, depth) = pending.popLast() {
            if isCancelled() { throw CancellationError() }
            let path = directory.path
            guard visited.insert(path).inserted else { continue }
            inspected += 1
            let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }

            let gitEntry = directory.appending(path: ".git")
            if let gitValues = try? gitEntry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
               gitValues.isSymbolicLink != true {
                // A .git file denotes a linked worktree or submodule; neither is an
                // independent checkout for duplicate reporting.
                if gitValues.isDirectory == true, let remote = readOrigin(at: gitEntry) {
                    byRemote[remote.match, default: (remote.label, [])].locations.append(directory)
                }
                continue
            }

            guard depth < maximumDepth,
                  let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { continue }
            for child in children {
                if isCancelled() { throw CancellationError() }
                if ignoredDirectories.contains(child.lastPathComponent) { continue }
                let childValues = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard childValues?.isDirectory == true, childValues?.isSymbolicLink != true else { continue }
                pending.append((child, depth + 1))
            }
        }

        return byRemote.values.compactMap { group in
            let unique = Array(Set(group.locations)).sorted { $0.path < $1.path }
            guard unique.count > 1 else { return nil }
            return RepositoryGroup(remote: group.label, locations: unique)
        }.sorted { ($0.remote, $0.locations[0].path) < ($1.remote, $1.locations[0].path) }
    }

    private static func readOrigin(at gitDirectory: URL) -> (match: String, label: String)? {
        let config = gitDirectory.appending(path: "config")
        let descriptor = open(config.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maximumConfigBytes,
              let data = try? handle.read(upToCount: maximumConfigBytes + 1),
              data.count <= maximumConfigBytes, let text = String(data: data, encoding: .utf8) else { return nil }
        var inOrigin = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("[") {
                inOrigin = line.lowercased() == "[remote \"origin\"]"
                continue
            }
            guard inOrigin, let separator = line.firstIndex(of: "=") else { continue }
            if line[..<separator].trimmingCharacters(in: .whitespaces).lowercased() == "url" {
                return normalizeRemote(String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private static func normalizeRemote(_ input: String) -> (match: String, label: String)? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        var relativeSCP = false
        // Convert common SCP syntax (git@host:owner/repo.git) to an SSH URL.
        if !value.contains("://"), let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/") {
            let authority = String(value[..<colon])
            if !authority.isEmpty {
                let path = value[value.index(after: colon)...]
                relativeSCP = !path.hasPrefix("/")
                value = "ssh://\(authority)\(relativeSCP ? "/" : "")\(path)"
            }
        }
        let standardPorts = ["https": 443, "http": 80, "ssh": 22, "git": 9418]
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), let standardPort = standardPorts[scheme],
              let host = components.host?.lowercased(), !host.isEmpty,
              components.query == nil, components.fragment == nil else { return nil }
        var path = components.percentEncodedPath
        guard !path.isEmpty, path != "/" else { return nil }
        let port = components.port.flatMap { $0 == standardPort ? nil : $0 }
        if host == "github.com", port == nil {
            path = path.lowercased()
            while path.hasSuffix("/") { path.removeLast() }
            if path.hasSuffix(".git") { path.removeLast(4) }
            let identity = host + path
            return (identity, identity)
        }
        // A server can resolve an SCP path relative to the login's home directory.
        // There is no portable way to match such paths to absolute repo URLs.
        guard !relativeSCP else { return nil }
        let authority = port.map { "\(host):\($0)" } ?? host
        let label = "\(scheme)://\(authority)\(path)"
        let match = scheme == "ssh" ? label + "#" + (components.percentEncodedUser ?? "") : label
        return (match, label)
    }
}
