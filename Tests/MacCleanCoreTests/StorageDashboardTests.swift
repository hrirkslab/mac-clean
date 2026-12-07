import Foundation
import Testing
@testable import MacCleanCore

struct StorageDashboardTests {
    @Test func assignsFilesToOneCategoryAndSkipsMountedVolumeDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("Users/test-user", isDirectory: true)
        let files = [
            ("Users/test-user/dev/checkout/source.swift", 19),
            ("Users/test-user/Library/Caches/tool/cache", 23),
            ("Users/test-user/Library/Application Support/tool/settings", 29),
            ("Users/test-user/notes.txt", 31),
            ("Users/another-user/archive.bin", 37),
            ("Applications/App.app/Contents/Info.plist", 41),
            ("Volumes/External/movie.mov", 97)
        ]
        defer { try? FileManager.default.removeItem(at: root) }

        for (path, size) in files {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: file)
        }
        let sparseImage = home.appendingPathComponent("dev/checkout/disk.img")
        try Data().write(to: sparseImage)
        let handle = try FileHandle(forWritingTo: sparseImage)
        let imageSize = 64 * 1024 * 1024
        try handle.truncate(atOffset: UInt64(imageSize))
        try handle.close()

        let report = try StorageDashboard.scanVolume(root: root, home: home, isCancelled: { false })
        let byName = Dictionary(uniqueKeysWithValues: report.items.map { ($0.name, $0.logicalBytes) })
        #expect(byName == [
            "Development projects": Int64(imageSize + 19),
            "Personal caches": 23,
            "Application support": 29,
            "Other home files": 31,
            "Users": 37,
            "Applications": 41
        ])
        let projects = try #require(report.items.first { $0.name == "Development projects" })
        #expect(projects.allocatedBytes < projects.logicalBytes)
        #expect(report.skippedCount == 1)
    }
}
