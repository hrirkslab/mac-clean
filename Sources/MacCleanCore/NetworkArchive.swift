import CryptoKit
import Darwin
import Foundation

public struct ArchiveReceipt: Sendable {
    public let source: URL
    public let destination: URL
    public let canMoveOriginalToTrash: Bool
    fileprivate let sourceIdentity: ArchiveIdentity
    fileprivate let destinationIdentity: ArchiveIdentity
    fileprivate let directoryIdentity: ArchiveDirectory
    fileprivate let digest: SHA256.Digest
}

public enum NetworkArchive {
    public static func canArchive(to directory: URL) -> Bool {
        guard let fd = try? openDirectory(directory) else { return false }
        defer { close(fd) }
        return isNetwork(fd)
    }

    public static func copy(source: URL, to directory: URL, isCancelled: () -> Bool = { false }) throws -> ArchiveReceipt {
        try copy(source: source, to: directory, home: FileManager.default.homeDirectoryForCurrentUser,
                 acceptsVolume: isNetwork, isCancelled: isCancelled)
    }

    public static func moveSourceToTrash(after receipt: ArchiveReceipt) throws {
        try removeSource(after: receipt, home: FileManager.default.homeDirectoryForCurrentUser, acceptsVolume: isNetwork) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    static func copy(source: URL, to directory: URL, home: URL, acceptsVolume: (Int32) -> Bool,
                     isCancelled: () -> Bool = { false }) throws -> ArchiveReceipt {
        if isCancelled() { throw CancellationError() }
        guard isEligibleSource(source, home: home) else { throw ArchiveError.unsupportedSource }
        let sourceParent = try openDirectory(source.deletingLastPathComponent())
        defer { close(sourceParent) }
        let sourceFile = try openFile(source.lastPathComponent, in: sourceParent)
        defer { close(sourceFile) }
        let original = try ArchiveIdentity.read(sourceFile)
        guard isLocal(sourceFile), try hasNoExtendedACL(sourceFile), original.linkCount == 1,
              original.flags == 0, original.mode & 0o7000 == 0
        else { throw ArchiveError.unsupportedMetadata }
        let attributes = try extendedAttributes(sourceFile)

        let target = try openDirectory(directory)
        defer { close(target) }
        guard acceptsVolume(target) else { throw ArchiveError.networkRequired }
        let targetIdentity = try ArchiveDirectory.read(target)
        let name = source.lastPathComponent
        var existing = stat()
        if fstatat(target, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw ArchiveError.destinationExists }
        guard errno == ENOENT else { throw posixError() }

        let staging = ".mac-clean-\(UUID().uuidString).partial"
        let stagedFile = openat(target, staging, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard stagedFile >= 0 else { throw posixError() }
        defer {
            var descriptor = stat()
            var entry = stat()
            if fstat(stagedFile, &descriptor) == 0, fstatat(target, staging, &entry, AT_SYMLINK_NOFOLLOW) == 0,
               entry.st_dev == descriptor.st_dev, entry.st_ino == descriptor.st_ino {
                _ = unlinkat(target, staging, 0)
            }
            close(stagedFile)
        }

        let digest = try stream(sourceFile, copyingTo: stagedFile, isCancelled: isCancelled)
        guard fcopyfile(sourceFile, stagedFile, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR)) == 0 else {
            throw ArchiveError.unsupportedMetadata
        }
        guard fsync(stagedFile) == 0 else { throw posixError() }
        guard lseek(stagedFile, 0, SEEK_SET) == 0 else { throw posixError() }
        guard try stream(stagedFile, isCancelled: isCancelled) == digest else { throw ArchiveError.verificationFailed }
        let stagedMetadata = try ArchiveIdentity.read(stagedFile)
        guard stagedMetadata.mode == original.mode, stagedMetadata.modified == original.modified,
              try extendedAttributes(stagedFile) == attributes else { throw ArchiveError.unsupportedMetadata }
        guard try ArchiveIdentity.read(sourceFile) == original,
              try matchesPath(source, original), try matchesDirectory(directory, targetIdentity, acceptsVolume)
        else { throw ArchiveError.changed }
        var stagedIdentity = stat()
        var stagedEntry = stat()
        guard fstat(stagedFile, &stagedIdentity) == 0,
              fstatat(target, staging, &stagedEntry, AT_SYMLINK_NOFOLLOW) == 0,
              stagedIdentity.st_dev == stagedEntry.st_dev, stagedIdentity.st_ino == stagedEntry.st_ino
        else { throw ArchiveError.changed }
        if isCancelled() { throw CancellationError() }

        guard renameatx_np(target, staging, target, name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ArchiveError.destinationExists }
            throw posixError()
        }
        let published = try ArchiveIdentity.read(stagedFile)
        let destination = directory.appendingPathComponent(name)
        guard try matchesPath(destination, published) else { throw ArchiveError.changed }
        return ArchiveReceipt(source: source, destination: destination,
                              canMoveOriginalToTrash: isUntrackedExport(source, home: home),
                              sourceIdentity: original,
                              destinationIdentity: published, directoryIdentity: targetIdentity, digest: digest)
    }

    static func removeSource(after receipt: ArchiveReceipt, home: URL, acceptsVolume: (Int32) -> Bool,
                             trash: (URL) throws -> Void) throws {
        guard isEligibleSource(receipt.source, home: home) else { throw ArchiveError.unsupportedSource }
        guard receipt.canMoveOriginalToTrash, isUntrackedExport(receipt.source, home: home) else {
            throw ArchiveError.trackedExport
        }
        let sourceParent = try openDirectory(receipt.source.deletingLastPathComponent())
        defer { close(sourceParent) }
        let source = try openFile(receipt.source.lastPathComponent, in: sourceParent)
        defer { close(source) }
        let directory = receipt.destination.deletingLastPathComponent()
        let target = try openDirectory(directory)
        defer { close(target) }
        guard acceptsVolume(target), try ArchiveDirectory.read(target) == receipt.directoryIdentity
        else { throw ArchiveError.changed }
        let destination = try openFile(receipt.destination.lastPathComponent, in: target)
        defer { close(destination) }
        guard try ArchiveIdentity.read(source) == receipt.sourceIdentity, try hasNoExtendedACL(source),
              try ArchiveIdentity.read(destination) == receipt.destinationIdentity,
              try extendedAttributes(source) == extendedAttributes(destination),
              try stream(destination) == receipt.digest, try stream(source) == receipt.digest,
              try matchesDirectory(directory, receipt.directoryIdentity, acceptsVolume),
              try matchesPath(receipt.destination, receipt.destinationIdentity),
              try matchesPath(receipt.source, receipt.sourceIdentity)
        else { throw ArchiveError.changed }
        try trash(receipt.source)
    }

    static func isEligibleSource(_ source: URL, home: URL) -> Bool {
        let homeParts = home.pathComponents
        let parts = source.pathComponents
        guard source.isFileURL, parts.starts(with: homeParts), parts.count > homeParts.count + 1
        else { return false }
        let relative = parts.dropFirst(homeParts.count)
        let privateNames: Set<String> = ["credentials", "kubeconfig", "cookies", "login data", "secrets", "passwords", "id_rsa", "id_ed25519"]
        let privateExtensions: Set<String> = ["pem", "key", "p12", "pfx", "mobileprovision", "ovpn", "kdbx", "keychain", "keychain-db", "zsh_history"]
        let fileName = source.deletingPathExtension().lastPathComponent.lowercased()
        let export = isVideoExport(source, home: home)
        guard let root = relative.first, export || ["Documents", "Downloads", "Desktop", "Movies", "Music", "Pictures"].contains(root),
              relative.allSatisfy({ !$0.hasPrefix(".") }),
              !privateNames.contains(fileName), !privateExtensions.contains(source.pathExtension.lowercased())
        else { return false }
        var folder = home
        var insideExport = false
        for component in relative.dropLast() {
            folder.appendPathComponent(component, isDirectory: true)
            insideExport = insideExport || exportFolders.contains(component)
            guard let values = try? folder.resourceValues(forKeys: [.isPackageKey, .isUbiquitousItemKey]),
                  values.isPackage != true, values.isUbiquitousItem != true else { return false }
            if (!export || insideExport) && StorageAdvice.projectMarkers.contains(where: {
                      var statInfo = stat()
                      return lstat(folder.appendingPathComponent($0).path, &statInfo) == 0
                  }) { return false }
        }
        let values = try? source.resourceValues(forKeys: [.isUbiquitousItemKey, .isRegularFileKey])
        return values?.isRegularFile == true && values?.isUbiquitousItem != true
    }

    static let exportFolders: Set<String> = ["output", "exports", "renders"]

    static func isVideoExport(_ source: URL, home: URL) -> Bool {
        let parts = source.pathComponents
        let relative = parts.dropFirst(home.pathComponents.count)
        return parts.starts(with: home.pathComponents) && relative.first == "video-gen" &&
            !exportFolders.isDisjoint(with: relative.dropLast()) &&
            ["mp4", "mov", "m4v", "mkv", "webm"].contains(source.pathExtension.lowercased())
    }

    private static func isUntrackedExport(_ file: URL, home: URL) -> Bool {
        guard isVideoExport(file, home: home) else { return true }
        let root = home.appendingPathComponent("video-gen", isDirectory: true).path
        var folder = file.deletingLastPathComponent()
        while folder.path == root || folder.path.hasPrefix(root + "/") {
            var info = stat()
            if lstat(folder.appendingPathComponent(".git").path, &info) == 0 {
                return (try? LocalGit.status(["ls-files", "--error-unmatch", "--", file.lastPathComponent],
                                             in: file.deletingLastPathComponent())) == 1
            }
            folder.deleteLastPathComponent()
        }
        return true
    }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.pathComponents.first == "/" else { throw ArchiveError.changed }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw posixError() }
        for part in url.pathComponents.dropFirst() {
            guard part != "..", part != "." else { close(current); throw ArchiveError.changed }
            let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let error = errno
            close(current)
            guard next >= 0 else { throw posixError(error) }
            current = next
        }
        return current
    }

    private static func openFile(_ name: String, in directory: Int32) throws -> Int32 {
        let file = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw posixError() }
        do {
            _ = try ArchiveIdentity.read(file)
            return file
        } catch {
            close(file)
            throw error
        }
    }

    private static func matchesPath(_ url: URL, _ identity: ArchiveIdentity) throws -> Bool {
        let parent = try openDirectory(url.deletingLastPathComponent())
        defer { close(parent) }
        let file = try openFile(url.lastPathComponent, in: parent)
        defer { close(file) }
        return try ArchiveIdentity.read(file) == identity
    }

    private static func matchesDirectory(_ url: URL, _ identity: ArchiveDirectory, _ acceptsVolume: (Int32) -> Bool) throws -> Bool {
        let fd = try openDirectory(url)
        defer { close(fd) }
        return try acceptsVolume(fd) && ArchiveDirectory.read(fd) == identity
    }

    private static func isNetwork(_ fd: Int32) -> Bool {
        var filesystem = statfs()
        return fstatfs(fd, &filesystem) == 0 && filesystem.f_flags & UInt32(MNT_LOCAL) == 0
    }

    private static func isLocal(_ fd: Int32) -> Bool {
        var filesystem = statfs()
        return fstatfs(fd, &filesystem) == 0 && filesystem.f_flags & UInt32(MNT_LOCAL) != 0
    }

    private static func hasNoExtendedACL(_ file: Int32) throws -> Bool {
        guard let acl = acl_get_fd_np(file, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT || errno == ENOTSUP { return true }
            throw posixError()
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        let result = acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry)
        if result == 0 { return entry == nil }
        return errno == EINVAL || errno == ENOENT
    }

    private static func extendedAttributes(_ file: Int32) throws -> [String: Data] {
        let nameCount = flistxattr(file, nil, 0, 0)
        if nameCount == 0 || (nameCount < 0 && errno == ENOTSUP) { return [:] }
        guard nameCount > 0, nameCount <= 65_536 else { throw ArchiveError.unsupportedMetadata }
        var buffer = [UInt8](repeating: 0, count: nameCount)
        let readNames = buffer.withUnsafeMutableBytes { flistxattr(file, $0.baseAddress, $0.count, 0) }
        guard readNames == nameCount else { throw ArchiveError.unsupportedMetadata }
        var remaining = 16 * 1024 * 1024
        var attributes: [String: Data] = [:]
        for bytes in buffer.split(separator: 0) {
            guard let name = String(bytes: bytes, encoding: .utf8) else { throw ArchiveError.unsupportedMetadata }
            let size = fgetxattr(file, name, nil, 0, 0, 0)
            guard size >= 0, size <= remaining else { throw ArchiveError.unsupportedMetadata }
            var value = Data(count: size)
            let readValue = value.withUnsafeMutableBytes { fgetxattr(file, name, $0.baseAddress, $0.count, 0, 0) }
            guard readValue == size else { throw ArchiveError.unsupportedMetadata }
            attributes[name] = value
            remaining -= size
        }
        return attributes
    }

    private static func stream(_ source: Int32, copyingTo destination: Int32? = nil,
                               isCancelled: () -> Bool = { false }) throws -> SHA256.Digest {
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            if isCancelled() { throw CancellationError() }
            let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
            if count == 0 { return hash.finalize() }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            try buffer.withUnsafeBytes { bytes in
                let block = UnsafeRawBufferPointer(rebasing: bytes[..<count])
                hash.update(bufferPointer: block)
                guard let destination, let address = block.baseAddress else { return }
                var offset = 0
                while offset < count {
                    let written = write(destination, address + offset, count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw posixError(written == 0 ? EIO : errno) }
                    offset += written
                }
            }
        }
    }
}

private func posixError(_ code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

private enum ArchiveError: LocalizedError {
    case unsupportedSource, unsupportedMetadata, changed, destinationExists, networkRequired, verificationFailed, trackedExport
    var errorDescription: String? {
        switch self {
        case .unsupportedSource: "Choose an ordinary local file from a personal folder or a rendered video from a video-gen export folder."
        case .unsupportedMetadata: "Mac Clean could not safely preserve this file's permissions or metadata on the destination. The original was kept."
        case .changed: "The original, archive, or network folder changed. The original was kept."
        case .destinationExists: "A file with this name already exists in the destination. Choose another folder."
        case .networkRequired: "Choose a mounted network folder."
        case .verificationFailed: "The network copy did not match the original. The original was kept."
        case .trackedExport: "This export is Git-tracked or its Git status could not be verified. The original was kept."
        }
    }
}

fileprivate struct ArchiveDirectory: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    static func read(_ descriptor: Int32) throws -> Self {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw posixError() }
        return Self(device: value.st_dev, inode: value.st_ino)
    }
}

fileprivate struct ArchiveIdentity: Equatable, Sendable {
    let directoryEntry: ArchiveDirectory
    let size: off_t
    let linkCount: nlink_t
    let mode: mode_t
    let flags: UInt32
    let modified: Int
    let modifiedNanos: Int
    let changed: Int
    let changedNanos: Int

    static func read(_ descriptor: Int32) throws -> Self {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw posixError() }
        guard value.st_mode & S_IFMT == S_IFREG else { throw ArchiveError.unsupportedSource }
        return Self(directoryEntry: ArchiveDirectory(device: value.st_dev, inode: value.st_ino),
                    size: value.st_size, linkCount: value.st_nlink, mode: value.st_mode & 0o7777,
                    flags: value.st_flags, modified: value.st_mtimespec.tv_sec,
                    modifiedNanos: value.st_mtimespec.tv_nsec, changed: value.st_ctimespec.tv_sec,
                    changedNanos: value.st_ctimespec.tv_nsec)
    }
}
