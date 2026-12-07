import Foundation
import Testing
@testable import MacCleanCore

struct NetworkArchiveTests {
    @Test func copiesWithoutRemovingOriginalAndRevalidatesBeforeTrash() throws {
        try fixture { home, source, destination in
            let receipt = try NetworkArchive.copy(source: source, to: destination, home: home, acceptsVolume: { _ in true })
            #expect(try Data(contentsOf: receipt.destination) == Data("archive fixture".utf8))
            #expect(FileManager.default.fileExists(atPath: source.path))

            var approved = false
            try NetworkArchive.removeSource(after: receipt, home: home, acceptsVolume: { _ in true }) { url in
                #expect(url == source)
                approved = true
            }
            #expect(approved)

            try Data("changed archive".utf8).write(to: receipt.destination)
            #expect(throws: (any Error).self) {
                try NetworkArchive.removeSource(after: receipt, home: home, acceptsVolume: { _ in true }) { _ in
                    Issue.record("Changed archive must not authorize Trash")
                }
            }
            #expect(FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test func refusesLocalDestinationsCollisionsAndSymlinks() throws {
        try fixture { home, source, destination in
            #expect(!NetworkArchive.canArchive(to: destination))
            let occupied = destination.appendingPathComponent(source.lastPathComponent)
            try Data("existing".utf8).write(to: occupied)
            #expect(throws: (any Error).self) {
                try NetworkArchive.copy(source: source, to: destination, home: home, acceptsVolume: { _ in true })
            }
            #expect(try Data(contentsOf: occupied) == Data("existing".utf8))

            let alias = source.deletingLastPathComponent().appendingPathComponent("alias.mov")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
            #expect(throws: (any Error).self) {
                try NetworkArchive.copy(source: alias, to: destination, home: home, acceptsVolume: { _ in true })
            }
            #expect(!NetworkArchive.isEligibleSource(home.appendingPathComponent(".codex/sessions/log.jsonl"), home: home))
            #expect(!NetworkArchive.isEligibleSource(home.appendingPathComponent("Library/Application Support/Browser/Cookies"), home: home))
            let credentials = source.deletingLastPathComponent().appendingPathComponent("credentials.json")
            try Data("fixture".utf8).write(to: credentials)
            #expect(!NetworkArchive.isEligibleSource(credentials, home: home))
            let project = source.deletingLastPathComponent().appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            try Data().write(to: project.appendingPathComponent("Package.swift"))
            let projectFile = project.appendingPathComponent("project.mov")
            try Data("fixture".utf8).write(to: projectFile)
            #expect(!NetworkArchive.isEligibleSource(projectFile, home: home))
        }
    }

    @Test func cancellationLeavesNoStagingFile() throws {
        try fixture { home, source, destination in
            var checks = 0
            #expect(throws: CancellationError.self) {
                try NetworkArchive.copy(source: source, to: destination, home: home, acceptsVolume: { _ in true }) {
                    checks += 1
                    return checks >= 2
                }
            }
            let entries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            #expect(entries.isEmpty)
            #expect(FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test func gitTrackedVideoExportCanBeCopiedButKeepsItsOriginal() throws {
        try fixture { home, _, destination in
            let project = home.appendingPathComponent("video-gen/channel", isDirectory: true)
            let output = project.appendingPathComponent("output", isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let video = output.appendingPathComponent("episode.mp4")
            try Data("render fixture".utf8).write(to: video)
            let initStatus = try LocalGit.status(["init", "--quiet"], in: project)
            try #require(initStatus == 0)
            let addStatus = try LocalGit.status(["add", "--", "output/episode.mp4"], in: project)
            try #require(addStatus == 0)
            let receipt = try NetworkArchive.copy(source: video, to: destination, home: home, acceptsVolume: { _ in true })
            #expect(!receipt.canMoveOriginalToTrash)
            #expect(throws: (any Error).self) {
                try NetworkArchive.removeSource(after: receipt, home: home, acceptsVolume: { _ in true }) { _ in
                    Issue.record("Git-tracked source must stay in place")
                }
            }
        }
    }

    private func fixture(_ test: (URL, URL, URL) throws -> Void) throws {
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        let destination = home.appendingPathComponent("Archive", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let file = downloads.appendingPathComponent("footage.mov")
        try Data("archive fixture".utf8).write(to: file)
        try test(home, file, destination)
    }
}
