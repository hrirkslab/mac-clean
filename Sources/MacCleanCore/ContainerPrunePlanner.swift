import Foundation

/// Pure selection and wording logic for container pruning, kept out of the UI so it can be tested.
public enum ContainerPrunePlanner {
    /// What "Prune all safe" removes: dangling images, stopped containers and build cache.
    /// Never volumes and never tagged-but-unused images, whatever is passed in.
    public static func safeResources(in report: ContainerInventoryReport) -> [ContainerResource] {
        report.resources.filter { $0.category.isSafe }
    }

    public static func resources(in category: ContainerResource.Category, of report: ContainerInventoryReport) -> [ContainerResource] {
        report.resources.filter { $0.category == category }
    }

    /// Sum of the known sizes, and whether any item had no size (containers and volumes may not).
    public static func reclaimable(_ resources: [ContainerResource]) -> (bytes: Int64, isPartial: Bool) {
        var total: Int64 = 0
        var partial = false
        for resource in resources {
            if let bytes = resource.bytes {
                let (sum, overflow) = total.addingReportingOverflow(bytes)
                total = overflow ? Int64.max : sum
            } else {
                partial = true
            }
        }
        return (total, partial)
    }

    public static func sizeText(_ resources: [ContainerResource]) -> String {
        let (bytes, partial) = reclaimable(resources)
        let text = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return partial ? "at least \(text)" : text
    }

    /// "Stopped container · web (1a2b3c4d5e6f)" style line naming exactly what will be removed.
    public static func line(for resource: ContainerResource) -> String {
        let kind: String
        switch resource.category {
        case .danglingImage: kind = "Dangling image"
        case .unusedImage: kind = "Unused image"
        case .stoppedContainer: kind = "Stopped container"
        case .buildCache: kind = "Build cache"
        case .unusedVolume: kind = "Volume"
        }
        let short = String(resource.id.replacingOccurrences(of: "sha256:", with: "").prefix(12))
        let identity = resource.category == .buildCache || resource.name == resource.id || resource.name == short
            ? resource.name : "\(resource.name) (\(short))"
        if let bytes = resource.bytes, resource.category == .buildCache {
            return "\(kind) · up to \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        if let bytes = resource.bytes {
            return "\(kind) · \(identity) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        return "\(kind) · \(identity)"
    }

    /// The first `limit` lines, then "and N more".
    public static func listing(_ lines: [String], limit: Int = 15) -> String {
        guard lines.count > limit else { return lines.map { "• " + $0 }.joined(separator: "\n") }
        return (lines.prefix(limit).map { "• " + $0 } + ["…and \(lines.count - limit) more"]).joined(separator: "\n")
    }
}
