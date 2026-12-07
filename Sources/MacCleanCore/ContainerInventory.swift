import Foundation

/// One removable thing reported by a container engine.
public struct ContainerResource: Sendable, Hashable, Codable {
    public enum Category: String, Sendable, CaseIterable, Codable {
        case danglingImage = "Dangling images"
        case stoppedContainer = "Stopped containers"
        case buildCache = "Build cache"
        case unusedImage = "Unused images"
        case unusedVolume = "Unused volumes"

        /// Covered by "Prune All Safe". Volumes hold user data and unused images may be wanted again.
        public var isSafe: Bool { self == .danglingImage || self == .stoppedContainer || self == .buildCache }
    }

    public let category: Category
    public let id: String
    public let name: String
    public let detail: String
    public let bytes: Int64?
    public let labels: [String: String]
    /// Image tags (`repo:tag`) for images; empty for everything else.
    public var tags: [String] = []
}

public struct ContainerUsageRow: Sendable, Codable {
    public let type: String
    public let size: String
    public let reclaimable: String
}

public struct ContainerInventoryReport: Sendable {
    public let target: ContainerTarget
    public let resources: [ContainerResource]
    public let usage: [ContainerUsageRow]
    public let runningContainers: Int

    init(target: ContainerTarget, resources: [ContainerResource], usage: [ContainerUsageRow], runningContainers: Int) {
        self.target = target
        self.resources = resources
        self.usage = usage
        self.runningContainers = runningContainers
    }
}

extension ContainerInventoryReport {
    /// Rebuilds a report from a saved snapshot for a live target. The resources are the saved
    /// listing only: `ContainerInventory.remove` inspects the engine again before removing anything.
    public init(target: ContainerTarget, snapshot: ContainerReportSnapshot) {
        self.init(target: target, resources: snapshot.resources, usage: snapshot.usage,
                  runningContainers: snapshot.runningContainers)
    }
}

/// What is saved of a `ContainerInventoryReport`. The engine is kept by name and kind only; the
/// socket or endpoint identity is never persisted and is found again with `ContainerCleanup.targets()`.
public struct ContainerReportSnapshot: Sendable, Codable, Equatable {
    public let engineName: String
    /// "docker" or "podman".
    public let engineKind: String
    public let resources: [ContainerResource]
    public let usage: [ContainerUsageRow]
    public let runningContainers: Int

    public init(engineName: String, engineKind: String, resources: [ContainerResource],
                usage: [ContainerUsageRow], runningContainers: Int) {
        self.engineName = engineName
        self.engineKind = engineKind
        self.resources = resources
        self.usage = usage
        self.runningContainers = runningContainers
    }

    public init(_ report: ContainerInventoryReport) {
        self.init(engineName: report.target.name, engineKind: report.target.engine == .docker ? "docker" : "podman",
                  resources: report.resources, usage: report.usage, runningContainers: report.runningContainers)
    }

    /// True when `target` is the engine this snapshot was taken from (same name and kind).
    public func matches(_ target: ContainerTarget) -> Bool {
        target.name == engineName && (target.engine == .docker ? "docker" : "podman") == engineKind
    }
}

extension ContainerUsageRow: Equatable {}

public struct ContainerRemovalResult: Sendable {
    public let removed: Int
    public let removedBytes: Int64
    public let skipped: Int
    /// Names of requested items that were no longer present (or no longer safe) at the re-check.
    public let skippedNames: [String]
    public let failures: [String]
    public let before: [ContainerUsageRow]
    public let after: ContainerInventoryReport?
}

public enum ContainerInventory {
    static let perCategoryLimit = 500

    public static func inspect(_ target: ContainerTarget, isCancelled: () -> Bool = { false }) throws -> ContainerInventoryReport {
        let tool = target.engine == .docker ? "docker" : "podman"
        func call(_ arguments: [String], timeout: TimeInterval = 30) throws -> String {
            if isCancelled() { throw CancellationError() }
            let connection = try ContainerCleanup.connectionArguments(for: target)
            return try ContainerCleanup.run(tool, connection + arguments, timeout: timeout, outputLimit: 4 * 1024 * 1024)
        }
        // Read-only commands only.
        let images = try call(["images", "--all", "--no-trunc", "--format", "json"])
        let containers = try call(["ps", "--all", "--no-trunc", "--size", "--format", "json"], timeout: 60)
        let volumes = try call(["volume", "ls", "--filter", "dangling=true", "--format", "json"])
        let df = try call(["system", "df", "--format", "json"])
        // Authoritative in-use set: the image ID of every container, running or stopped. If this
        // cannot be read, the review fails rather than guessing which images are free.
        let ids = containerIDs(containers)
        var imageIDs: [String] = []
        if !ids.isEmpty {
            let output = try call(["container", "inspect", "--format", "{{.Image}}", "--"] + ids)
            imageIDs = output.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        // Volume sizes are a best-effort extra; the review works without them.
        let verbose = (try? call(["system", "df", "-v", "--format", "json"], timeout: 90)) ?? ""
        return parse(target: target, images: images, containers: containers, danglingVolumes: volumes, systemDF: df,
                     containerImageIDs: imageIDs, volumeSizes: volumeSizes(verbose))
    }

    /// Removes exactly the given resources, by explicit ID, after re-reading the engine and dropping
    /// anything that is no longer present in the same category (a container that started, an image a
    /// container now uses, a volume now attached). Containers and images are removed without
    /// `--force`, so the engine itself also refuses running containers and images in use.
    /// Volumes are removed only when `volumesConfirmed` is true.
    public static func remove(_ resources: [ContainerResource], from report: ContainerInventoryReport,
                              volumesConfirmed: Bool = false,
                              isCancelled: () -> Bool = { false }) throws -> ContainerRemovalResult {
        try validate(resources, volumesConfirmed: volumesConfirmed)
        let current = try inspect(report.target, isCancelled: isCancelled)
        let present = Set(current.resources.map { Key($0) })
        let confirmed = resources.filter { present.contains(Key($0)) }
        let skippedNames = resources.filter { !present.contains(Key($0)) }.map(\.name)
        let tool = report.target.engine == .docker ? "docker" : "podman"
        var failures: [String] = []
        var removed = 0
        var removedBytes: Int64 = 0
        let commands = removalCommands(for: confirmed, engine: report.target.engine)
        if commands.contains(where: { $0.arguments.first == "builder" }) {
            try ContainerCleanup.requireDockerPlatform(report.target)
        }
        var failedIDs = Set<String>()
        for command in commands {
            if isCancelled() { break }
            let key = command.resource.category.rawValue + "/" + command.resource.id
            if failedIDs.contains(key) { continue }
            do {
                let connection = try ContainerCleanup.connectionArguments(for: report.target)
                let output = try ContainerCleanup.run(tool, connection + command.arguments, timeout: 300)
                if command.resource.category == .buildCache {
                    // Only what the engine says it reclaimed counts; the review figure is an upper bound.
                    removed += 1
                    removedBytes += reclaimedSpace(in: output) ?? 0
                } else if command.completesResource {
                    removed += 1
                    removedBytes += command.resource.bytes ?? 0
                }
            } catch {
                failedIDs.insert(key)
                failures.append("\(command.resource.name): \(error.localizedDescription)")
            }
        }
        let after = try? inspect(report.target)
        return ContainerRemovalResult(removed: removed, removedBytes: removedBytes, skipped: skippedNames.count,
                                      skippedNames: skippedNames, failures: failures, before: current.usage, after: after)
    }

    /// Enforced in code, ahead of any engine access: volumes need an explicit, separate confirmation.
    static func validate(_ resources: [ContainerResource], volumesConfirmed: Bool) throws {
        if !volumesConfirmed, resources.contains(where: { $0.category == .unusedVolume }) {
            throw ContainerError.volumesNotConfirmed
        }
    }

    struct Command: Equatable {
        let arguments: [String]
        let resource: ContainerResource
        /// True on the last command for a resource, so a multi-tag image is counted once.
        var completesResource = true
    }

    /// Parses "Total reclaimed space: 1.2GB" (decimal units) from `builder prune` output.
    static func reclaimedSpace(in output: String) -> Int64? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: "total reclaimed space:", options: .caseInsensitive) else { continue }
            let value = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            return parseSize(value)
        }
        return nil
    }

    /// One command per resource, as argument arrays (never a shell string). No `--force` anywhere and
    /// never `system prune`; build cache uses `builder prune` for Docker only.
    static func removalCommands(for resources: [ContainerResource], engine: ContainerTarget.Engine) -> [Command] {
        func commands(_ category: ContainerResource.Category, _ prefix: [String]) -> [Command] {
            resources.filter { $0.category == category && isSafeIdentifier($0.id) }
                .map { Command(arguments: prefix + ["--", $0.id], resource: $0) }
        }
        var result = commands(.stoppedContainer, ["rm"])
        result += commands(.danglingImage, ["rmi"])
        // An image with several tags cannot be removed by ID without --force, so each tag is removed
        // in turn; removing the last tag removes the image.
        for image in resources where image.category == .unusedImage {
            var seen = Set<String>()
            let tags = image.tags.filter { isSafeIdentifier($0) && seen.insert($0).inserted }
            let targets = tags.count > 1 ? tags : (isSafeIdentifier(image.id) ? [image.id] : [])
            for (offset, target) in targets.enumerated() {
                result.append(Command(arguments: ["rmi", "--", target], resource: image,
                                      completesResource: offset == targets.count - 1))
            }
        }
        result += commands(.unusedVolume, ["volume", "rm"])
        if engine == .docker, let cache = resources.first(where: { $0.category == .buildCache }) {
            result.append(Command(arguments: ["builder", "prune", "--force"], resource: cache))
        }
        return result
    }

    static func isSafeIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255, !value.hasPrefix("-") else { return false }
        return value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-:/@".unicodeScalars.contains($0) }
    }

    private struct Key: Hashable {
        let category: ContainerResource.Category
        let id: String
        init(_ resource: ContainerResource) { category = resource.category; id = resource.id }
    }

    // MARK: Parsing

    static func parse(target: ContainerTarget, images: String, containers: String, danglingVolumes: String,
                      systemDF: String, containerImageIDs: [String] = [], volumeSizes: [String: Int64] = [:]) -> ContainerInventoryReport {
        let containerRows = objects(containers)
        // Every container, running or stopped, keeps its image in use.
        var usedRefs = Set<String>()
        var usedIDs = Set<String>()
        for id in containerImageIDs { usedIDs.insert(normalizeImageRef(id)) }
        var resources: [ContainerResource] = []
        var running = 0
        for row in containerRows {
            let state = (string(row, "State") ?? "").lowercased()
            for key in ["ImageID", "Image"] {
                guard let value = string(row, key) else { continue }
                usedRefs.insert(normalizeImageRef(value))
                if isHexID(normalizeImageRef(value)) { usedIDs.insert(normalizeImageRef(value)) }
            }
            guard let id = string(row, "ID", "Id") else { continue }
            // Only containers in a clearly stopped state are offered; anything else is left alone.
            if ["running", "paused", "restarting", "removing"].contains(state) { running += 1; continue }
            guard ["exited", "created", "dead", "stopped", "configured"].contains(state) else { continue }
            let name = names(row).first ?? String(id.prefix(12))
            resources.append(ContainerResource(category: .stoppedContainer, id: id, name: name,
                                               detail: [string(row, "Image"), string(row, "Status")].compactMap { $0 }.joined(separator: " · "),
                                               bytes: bytes(row, "Size"), labels: labels(row)))
        }

        // One entry per image ID: an image with several tags appears once per tag in `images`.
        var order: [String] = []
        var merged: [String: (row: [String: Any], id: String, tags: [String])] = [:]
        for row in objects(images) {
            guard let id = string(row, "ID", "Id") else { continue }
            let key = normalizeImageRef(id)
            if var existing = merged[key] {
                existing.tags += repoTags(row).filter { !existing.tags.contains($0) }
                merged[key] = existing
            } else {
                order.append(key)
                merged[key] = (row, id, repoTags(row))
            }
        }
        for key in order {
            guard let entry = merged[key] else { continue }
            let inUse = !usedRefs.isDisjoint(with: Set(entry.tags.map(normalizeImageRef) + [key]))
                || usedIDs.contains { sameImageID($0, key) }
            if inUse { continue }
            let dangling = entry.tags.isEmpty && (bool(entry.row, "Dangling") ?? true)
            let name = entry.tags.first ?? "<none>:<none>"
            let extra = entry.tags.count > 1 ? " · +\(entry.tags.count - 1) more tags" : ""
            resources.append(ContainerResource(category: dangling ? .danglingImage : .unusedImage, id: entry.id, name: name,
                                               detail: "Image " + String(key.prefix(12)) + extra,
                                               bytes: bytes(entry.row, "Size"), labels: labels(entry.row), tags: entry.tags))
        }

        for row in objects(danglingVolumes) {
            guard let name = string(row, "Name") else { continue }
            resources.append(ContainerResource(category: .unusedVolume, id: name, name: name,
                                               detail: "Volume · " + (string(row, "Driver") ?? "local") + " driver · may hold data",
                                               bytes: volumeSizes[name], labels: labels(row)))
        }

        var usage: [ContainerUsageRow] = []
        for row in objects(systemDF) {
            guard let type = string(row, "Type") else { continue }
            let size = bytes(row, "RawSize", "Size")
            let reclaimable = bytes(row, "RawReclaimable", "Reclaimable")
            usage.append(ContainerUsageRow(type: type,
                                           size: size.map(format) ?? (string(row, "Size") ?? "—"),
                                           reclaimable: string(row, "Reclaimable") ?? reclaimable.map(format) ?? "—"))
            if target.engine == .docker, type.lowercased().contains("build"), let reclaimable, reclaimable > 0 {
                resources.append(ContainerResource(category: .buildCache, id: "build-cache", name: "Build cache",
                                                   detail: "BuildKit cache not used by running builds",
                                                   bytes: reclaimable, labels: [:]))
            }
        }

        var limited: [ContainerResource] = []
        for category in ContainerResource.Category.allCases {
            limited += resources.filter { $0.category == category }
                .sorted { ($0.bytes ?? -1) == ($1.bytes ?? -1) ? $0.name < $1.name : ($0.bytes ?? -1) > ($1.bytes ?? -1) }
                .prefix(perCategoryLimit)
        }
        return ContainerInventoryReport(target: target, resources: limited, usage: usage, runningContainers: running)
    }

    static func containerIDs(_ psOutput: String) -> [String] {
        objects(psOutput).compactMap { string($0, "ID", "Id") }.filter(isSafeIdentifier)
    }

    /// Best-effort volume sizes from `system df -v --format json`: `{"Volumes":[{"Name":..,"Size":"1.2GB"}]}`.
    static func volumeSizes(_ output: String) -> [String: Int64] {
        guard let data = output.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = root["Volumes"] as? [[String: Any]] else { return [:] }
        var result: [String: Int64] = [:]
        for row in rows {
            if let name = string(row, "Name"), let size = bytes(row, "Size"), size >= 0 { result[name] = size }
        }
        return result
    }

    static func isHexID(_ value: String) -> Bool {
        value.count >= 12 && value.unicodeScalars.allSatisfy { "0123456789abcdef".unicodeScalars.contains($0) }
    }

    /// Image IDs match when one is a prefix of the other (short vs. full IDs), both at least 12 hex digits.
    static func sameImageID(_ a: String, _ b: String) -> Bool {
        isHexID(a) && isHexID(b) && (a.hasPrefix(b) || b.hasPrefix(a))
    }

    /// Docker prints one JSON object per line; Podman prints one JSON array.
    static func objects(_ output: String) -> [[String: Any]] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") {
            return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [[String: Any]] ?? []
        }
        return trimmed.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    /// Canonical form used only to decide "in use": strips `sha256:` and registry defaults and adds the
    /// implicit `:latest`. Matching more broadly can only keep more images out of the removable lists.
    static func normalizeImageRef(_ value: String) -> String {
        var ref = value
        if ref.hasPrefix("sha256:") { ref.removeFirst(7); return ref }
        if isHexID(ref) { return ref }
        for prefix in ["docker.io/library/", "docker.io/", "index.docker.io/library/"] where ref.hasPrefix(prefix) {
            ref.removeFirst(prefix.count)
            break
        }
        let last = ref.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ref
        if !last.contains(":") && !last.contains("@") && !ref.isEmpty { ref += ":latest" }
        return ref
    }

    private static func string(_ row: [String: Any], _ keys: String...) -> String? {
        for key in keys { if let value = row[key] as? String, !value.isEmpty { return value } }
        return nil
    }

    private static func bool(_ row: [String: Any], _ key: String) -> Bool? { row[key] as? Bool }

    private static func names(_ row: [String: Any]) -> [String] {
        if let list = row["Names"] as? [String] { return list }
        return (row["Names"] as? String)?.split(separator: ",").map(String.init) ?? []
    }

    private static func repoTags(_ row: [String: Any]) -> [String] {
        if let list = row["RepoTags"] as? [String] { return list.filter { $0 != "<none>:<none>" } }
        let repository = row["Repository"] as? String ?? "<none>"
        let tag = row["Tag"] as? String ?? "<none>"
        return repository == "<none>" ? [] : [repository + ":" + tag]
    }

    private static func labels(_ row: [String: Any]) -> [String: String] {
        if let map = row["Labels"] as? [String: String] { return map }
        guard let text = row["Labels"] as? String, !text.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in text.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            result[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        return result
    }

    static func bytes(_ row: [String: Any], _ keys: String...) -> Int64? {
        for key in keys {
            if let number = row[key] as? NSNumber { return number.int64Value }
            if let text = row[key] as? String, let value = parseSize(text) { return value }
        }
        return nil
    }

    /// Parses engine sizes such as "1.2GB", "512.3kB", "0B" or "1.5GB (40%)".
    static func parseSize(_ text: String) -> Int64? {
        let head = text.split(separator: " ").first.map(String.init) ?? text
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (suffix, scale) in units where head.hasSuffix(suffix) {
            guard let value = Double(head.dropLast(suffix.count)) else { return nil }
            return Int64(value * scale)
        }
        return nil
    }

    private static func format(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}
