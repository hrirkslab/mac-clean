import Foundation

/// Paths the person chose to hide from result lists.
///
/// Exclusions only affect what the interface shows. Scans, size totals, and cleanup safety
/// checks are unchanged. Hidden items cannot be selected for cleanup while they stay hidden.
public struct ResultExclusions: Sendable, Equatable {
    public static let limit = 500
    public private(set) var paths: [String]

    public init(paths: [String] = []) {
        self.paths = []
        for path in paths { _ = insert(path) }
    }

    /// Whether `url` is an excluded path or lies inside one.
    public func excludes(_ url: URL) -> Bool {
        guard !paths.isEmpty else { return false }
        let path = Self.normalize(url.path)
        return paths.contains { path == $0 || path.hasPrefix($0 == "/" ? $0 : $0 + "/") }
    }

    /// Adds `url`. Returns false when it is already covered or the list is full.
    @discardableResult
    public mutating func add(_ url: URL) -> Bool { insert(url.path) }

    public mutating func remove(_ path: String) {
        let normalized = Self.normalize(path)
        paths.removeAll { $0 == normalized }
    }

    private mutating func insert(_ raw: String) -> Bool {
        let path = Self.normalize(raw)
        guard !path.isEmpty, paths.count < Self.limit,
              !excludes(URL(fileURLWithPath: path)) else { return false }
        paths.append(path)
        paths.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return true
    }

    static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var value = (path as NSString).standardizingPath
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

public enum ResultSearch {
    /// Case- and diacritic-insensitive match of every whitespace-separated term against any field.
    public static func matches(_ query: String, _ fields: [String]) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return true }
        return terms.allSatisfy { term in
            fields.contains { $0.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}
