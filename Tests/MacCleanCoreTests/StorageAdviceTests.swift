import Foundation
import Testing
@testable import MacCleanCore

struct StorageAdviceTests {
    @Test func protectsRecentlyOpenedLargeFilesAndRecognizesGeneratedOutputs() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: home) }
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        let dev = home.appendingPathComponent("dev/SwiftApp", isDirectory: true)
        let apps = home.appendingPathComponent("Applications", isDirectory: true)
        for directory in [downloads, dev.appendingPathComponent(".build"), dev.appendingPathComponent("target"), apps.appendingPathComponent("Editor.app")] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data().write(to: dev.appendingPathComponent("Package.swift"))
        let now = Date()
        for name in ["recent.mov", "cold.mov"] {
            let url = downloads.appendingPathComponent(name)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 300 * 1024 * 1024)
            try handle.close()
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-120 * 86_400)], ofItemAtPath: url.path)
        }
        let app = apps.appendingPathComponent("Editor.app", isDirectory: true)
        let items = try StorageAdvice.scan(home: home, systemApplications: home.appendingPathComponent("None"),
                                           now: now, runningApplications: [app.path],
                                           lastUsed: { $0.lastPathComponent == "recent.mov" ? now : nil }, isCancelled: { false })
        #expect(items.filter { $0.kind == .keepLocal }.map(\.url.lastPathComponent) == ["recent.mov"])
        #expect(items.filter { $0.kind == .archive }.map(\.url.lastPathComponent) == ["cold.mov"])
        #expect(items.filter { $0.kind == .developer }.map(\.url.lastPathComponent) == [".build"])
        #expect(items.filter { $0.kind == .application }.first?.detail.contains("Running now") == true)
    }
}
