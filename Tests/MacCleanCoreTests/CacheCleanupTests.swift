import Foundation
import Testing
@testable import MacCleanCore

struct CacheCleanupTests {
    @Test func scansOnlyNamedDirectoriesAndMovesOnlyUnchangedIdentity() throws {
        try withFixture { root in
            let cache = root.appending(path: "npm-cache", directoryHint: .isDirectory)
            let unrelated = root.appending(path: "profile", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
            try Data(count: 64).write(to: cache.appending(path: "data"))
            let scope = try CacheScope(title: "Fixture", detail: "test", parent: root, leafNames: ["npm-cache"])
            let candidates = try CacheCleanup.scan(scopes: [scope])
            #expect(candidates.map(\.url.lastPathComponent) == ["npm-cache"])
            let candidate = try #require(candidates.first)
            #expect(candidate.allocatedBytes > 0)
            var trashed = false
            try CacheCleanup.move(candidate) { url in
                #expect(url.path == cache.path)
                trashed = true
            }
            #expect(trashed)
        }
    }

    @Test func rejectsSymlinkTargetsAndDetectsReplacement() throws {
        try withFixture { root in
            let actual = root.appending(path: "actual", directoryHint: .isDirectory)
            let alias = root.appending(path: "allowed", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
            let scope = try CacheScope(title: "Fixture", detail: "test", parent: root, leafNames: ["allowed"])
            #expect(try CacheCleanup.scan(scopes: [scope]).isEmpty)

            try FileManager.default.removeItem(at: alias)
            try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: false)
            try Data(count: 64).write(to: alias.appending(path: "data"))
            let candidate = try #require(try CacheCleanup.scan(scopes: [scope]).first)
            try FileManager.default.moveItem(at: alias, to: root.appending(path: "previous"))
            try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) {
                try CacheCleanup.move(candidate) { _ in Issue.record("A replacement must stay in place.") }
            }
        }
    }

    @Test func skipsBrowserProfileStorageAndCookies() throws {
        try withFixture { home in
            let paths = [
                "Library/Caches/Google/Chrome/Default/Cache/network",
                "Library/Caches/Google/Chrome/Default/Session Storage/session",
                "Library/Caches/Google/Chrome/Default/Cookies/data",
                "Library/Application Support/Google/Chrome/Default/Cache/data",
                "Library/Application Support/Google/Chrome/Default/Login Data/data",
                "Library/Caches/Codex/codex-browser-app/Cache/data",
                "Library/Caches/Codex/codex-browser-app/Session Storage/data",
                ".codex/sessions/test/data",
                ".claude/projects/test/data"
            ]
            for path in paths {
                let file = home.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(count: 128).write(to: file)
            }
            let candidates = try CacheCleanup.scan(scopes: CacheScope.production(home: home))
            #expect(Set(candidates.map(\.url.path)) == [
                home.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache").path,
                home.appendingPathComponent("Library/Caches/Codex/codex-browser-app/Cache").path
            ])
        }
    }

    @Test func cancellationStopsScanning() throws {
        try withFixture { root in
            let scope = try CacheScope(title: "Fixture", detail: "test", parent: root)
            #expect(throws: CancellationError.self) { try CacheCleanup.scan(scopes: [scope], isCancelled: { true }) }
        }
    }

    @Test func generatedCleanupRejectsTrackedFilesAndNestedCheckouts() throws {
        try withFixture { home in
            let project = home.appendingPathComponent("dev/app", isDirectory: true)
            let build = project.appendingPathComponent(".build", isDirectory: true)
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try Data().write(to: project.appendingPathComponent("Package.swift"))
            try Data(".build/\n".utf8).write(to: project.appendingPathComponent(".gitignore"))
            let product = build.appendingPathComponent("product")
            try Data("build output".utf8).write(to: product)
            try git(["init", "--quiet"], in: project)
            let candidate = try CacheCleanup.previewBuildOutput(build, home: home)

            let gitFile = build.appendingPathComponent("checkout/.git")
            try FileManager.default.createDirectory(at: gitFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("gitdir: ../worktree".utf8).write(to: gitFile)
            #expect(throws: (any Error).self) {
                try CacheCleanup.previewBuildOutput(build, home: home)
            }
            #expect(throws: (any Error).self) {
                try CacheCleanup.move(candidate) { _ in Issue.record("Nested checkout must stay in place") }
            }
            try FileManager.default.removeItem(at: gitFile)
            try git(["add", "--force", ".build/product"], in: project)
            #expect(throws: (any Error).self) {
                try CacheCleanup.previewBuildOutput(build, home: home)
            }
        }
    }

    private func git(_ arguments: [String], in project: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = project
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
