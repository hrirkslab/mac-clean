import Foundation
import Testing
import MacCleanCore

struct StorageScannerTests {
    @Test func aggregatesFoldersAndLimitsBothResultLists() throws {
        try withFixture { root in
            let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
            try Data(count: 30).write(to: documents.appending(path: "notes.txt"))
            try Data(count: 20).write(to: documents.appending(path: "archive.bin"))
            try Data(count: 40).write(to: root.appending(path: "movie.mov"))

            let result = try StorageScanner.scan(folder: root, resultLimit: 1)

            #expect(result.logicalBytes == 90)
            #expect(result.fileCount == 3)
            #expect(result.entries.map(\.url.lastPathComponent) == ["Documents"])
            #expect(result.entries.map(\.logicalBytes) == [50])
            #expect(result.largeFiles.map(\.url.lastPathComponent) == ["movie.mov"])
        }
    }

    @Test func doesNotFollowSymbolicLinks() throws {
        try withFixture { root in
            let actual = root.appending(path: "Actual", directoryHint: .isDirectory)
            let link = root.appending(path: "Shortcut")
            try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: false)
            try Data(count: 64).write(to: actual.appending(path: "file.bin"))
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: actual)
            try FileManager.default.createSymbolicLink(
                at: actual.appending(path: "Loop"),
                withDestinationURL: root
            )

            let result = try StorageScanner.scan(folder: root)

            #expect(result.fileCount == 1)
            #expect(result.logicalBytes == 64)
            #expect(result.entries.map(\.url.lastPathComponent) == ["Actual"])
        }
    }

    @Test func surfacesCancellationAndRejectsNonDirectoryRoots() throws {
        try withFixture { root in
            let file = root.appending(path: "file.bin")
            try Data(count: 32).write(to: file)

            #expect(throws: CancellationError.self) {
                try StorageScanner.scan(folder: root, isCancelled: { true })
            }
            #expect(throws: (any Error).self) {
                try StorageScanner.scan(folder: file)
            }
        }
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
