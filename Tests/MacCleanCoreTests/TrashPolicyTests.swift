import Foundation
import Testing
@testable import MacCleanCore

struct TrashPolicyTests {
    @Test func allowsOnlyStrictlyInsideHomeOutsideProtectedPlaces() throws {
        try withHome { home in
            func url(_ path: String) -> URL { home.appending(path: path) }
            #expect(TrashPolicy.isAllowed(url: url("Documents/x"), home: home))
            #expect(TrashPolicy.isAllowed(url: url("Downloads/big.zip"), home: home))
            #expect(TrashPolicy.isAllowed(url: url("Projects"), home: home))
            #expect(!TrashPolicy.isAllowed(url: home, home: home))
            for name in ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications", "documents"] {
                #expect(!TrashPolicy.isAllowed(url: url(name), home: home), "\(name)")
            }
            #expect(!TrashPolicy.isAllowed(url: url("Library/Caches/x"), home: home))
            #expect(!TrashPolicy.isAllowed(url: url("library/Preferences"), home: home))
            #expect(!TrashPolicy.isAllowed(url: URL(fileURLWithPath: "/System/Library"), home: home))
            #expect(!TrashPolicy.isAllowed(url: URL(fileURLWithPath: "/Applications/Safari.app"), home: home))
            #expect(!TrashPolicy.isAllowed(url: url("Documents/../Library/x"), home: home))
            #expect(!TrashPolicy.isAllowed(url: URL(fileURLWithPath: home.path + "-other/x"), home: home))
            #expect(TrashPolicy.refusalReason(url: url("Documents/x"), home: home) == nil)
            #expect(TrashPolicy.refusalReason(url: home, home: home) != nil)
        }
    }

    @Test func refusesSymlinksThatLeaveHomeOrEnterLibrary() throws {
        try withHome { home in
            let outside = home.deletingLastPathComponent().appending(path: "outside-" + UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: outside) }
            try FileManager.default.createDirectory(at: home.appending(path: "Library/Caches"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: home.appending(path: "Documents/real"), withIntermediateDirectories: true)
            let escape = home.appending(path: "Documents/escape")
            try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: outside)
            let intoLibrary = home.appending(path: "Documents/lib")
            try FileManager.default.createSymbolicLink(at: intoLibrary, withDestinationURL: home.appending(path: "Library/Caches"))
            let inside = home.appending(path: "Documents/alias")
            try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: home.appending(path: "Documents/real"))

            #expect(!TrashPolicy.isAllowed(url: escape, home: home))
            #expect(!TrashPolicy.isAllowed(url: escape.appending(path: "file"), home: home))
            #expect(!TrashPolicy.isAllowed(url: intoLibrary, home: home))
            #expect(TrashPolicy.isAllowed(url: inside, home: home))
        }
    }

    @Test func movesOnlyWhatIsStillThereAndAllowedAndReportsTheRest() throws {
        try withHome { home in
            let folder = home.appending(path: "Projects/old", directoryHint: .isDirectory)
            let child = folder.appending(path: "a.txt")
            let gone = home.appending(path: "Projects/gone.txt")
            let kept = home.appending(path: "Documents")
            let failing = home.appending(path: "Projects/locked.txt")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 4).write(to: child)
            try Data(count: 4).write(to: failing)
            struct Boom: Error {}
            var calls: [String] = []
            let report = TrashPolicy.moveToTrash([child, folder, gone, kept, home, failing], home: home) { url in
                calls.append(url.lastPathComponent)
                if url == failing { throw Boom() }
            }
            // The folder covers its own child; Documents and home are refused; gone is skipped.
            #expect(calls == ["old", "locked.txt"] || calls == ["locked.txt", "old"])
            #expect(report.trashed.map(\.lastPathComponent).contains("old"))
            #expect(report.skipped.count == 3)
            #expect(report.failures.count == 1)
            #expect(TrashPolicy.topLevel([child, folder]) == [folder])
        }
    }

    private func withHome(_ body: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "TrashPolicyTests-" + UUID().uuidString, directoryHint: .isDirectory)
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(home)
    }
}
