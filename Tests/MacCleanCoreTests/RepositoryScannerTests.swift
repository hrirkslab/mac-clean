import Foundation
import Testing
import MacCleanCore

struct RepositoryScannerTests {
    @Test func groupsEquivalentCredentialFreeRemotesButKeepsDifferentRepositoriesSeparate() throws {
        try withFixture { root in
            try makeRepository(root.appending(path: "one", directoryHint: .isDirectory), remote: "https://alice:secret@GitHub.com/Team/Project.git")
            try makeRepository(root.appending(path: "two", directoryHint: .isDirectory), remote: "git@github.com:team/project.git")
            try makeRepository(root.appending(path: "three", directoryHint: .isDirectory), remote: "https://github.com/team/other.git")

            let groups = try RepositoryScanner.scan(roots: [root], isCancelled: { false })

            #expect(groups.count == 1)
            #expect(groups[0].remote.localizedCaseInsensitiveContains("secret") == false)
            #expect(groups[0].locations.map(\.lastPathComponent) == ["one", "two"])
        }
    }

    @Test func ignoresWorktreeStyleGitFilesAndDependencyTrees() throws {
        try withFixture { root in
            try makeRepository(root.appending(path: "main", directoryHint: .isDirectory), remote: "https://example.com/team/repo.git")
            let linked = root.appending(path: "linked", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: false)
            try "gitdir: ../main/.git/worktrees/linked\n".write(to: linked.appending(path: ".git"), atomically: true, encoding: .utf8)
            let dependency = root.appending(path: "node_modules", directoryHint: .isDirectory).appending(path: "copy", directoryHint: .isDirectory)
            try makeRepository(dependency, remote: "https://example.com/team/repo.git")

            let groups = try RepositoryScanner.scan(roots: [root], isCancelled: { false })

            #expect(groups.isEmpty)
        }
    }

    @Test func cancellationIsPropagated() throws {
        try withFixture { root in
            #expect(throws: CancellationError.self) {
                try RepositoryScanner.scan(roots: [root], isCancelled: { true })
            }
        }
    }

    @Test func differentServicesAndQuerySelectedRepositoriesStaySeparate() throws {
        try withFixture { root in
            let origins = [
                "https://example.com/team/repo.git",
                "ssh://example.com/team/repo.git",
                "https://example.com/git?repo=one",
                "https://example.com/git?repo=two",
                "alice@example.com:repo",
                "bob@example.com:repo",
                "ssh://example.com/repo",
                "ssh://alice@example.com/repo",
                "ssh://bob@example.com/repo"
            ]
            for (index, remote) in origins.enumerated() {
                try makeRepository(root.appending(path: "copy-\(index)", directoryHint: .isDirectory), remote: remote)
            }
            #expect(try RepositoryScanner.scan(roots: [root], isCancelled: { false }).isEmpty)
        }
    }

    private func makeRepository(_ url: URL, remote: String) throws {
        let git = url.appending(path: ".git", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = \(remote)\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n".write(to: git.appending(path: "config"), atomically: true, encoding: .utf8)
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
