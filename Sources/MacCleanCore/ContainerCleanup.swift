import Darwin
import Foundation

public struct ContainerTarget: Sendable {
    public enum Engine: Sendable { case docker, podman }

    public let name: String
    public let engine: Engine
    fileprivate let endpoint: String
    fileprivate let identity: String?
    fileprivate let socket: SocketIdentity?
}

extension ContainerTarget {
    /// False for a Docker-compatible engine whose socket was not found: it is listed as not running
    /// and no command is ever sent to it.
    public var hasLocalEndpoint: Bool { engine == .podman || socket != nil }

    /// What the user can do to bring this engine up. Mac Clean never starts an engine itself.
    public var startHint: String {
        switch engine {
        case .podman: "Run `podman machine start` in Terminal, then refresh."
        case .docker:
            name.hasPrefix("Colima") ? "Run `colima start` in Terminal, then refresh."
                                     : "Open Docker Desktop and wait until it says it is running, then refresh."
        }
    }

    /// A target that points nowhere, for parser and command tests.
    static func placeholder(engine: Engine) -> ContainerTarget {
        ContainerTarget(name: "Test", engine: engine, endpoint: "", identity: nil, socket: nil)
    }
}

public struct ContainerReview: Sendable {
    public let target: ContainerTarget
    public let usageReport: String
    public let canPruneBuildCache: Bool
}

public enum ContainerCleanup {
    public static func targets() -> [ContainerTarget] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dockerTargets = [
            ("Docker Desktop", ".docker/run/docker.sock"),
            ("Colima (default)", ".colima/default/docker.sock"),
        ].compactMap { name, location -> ContainerTarget? in
            let path = home.appendingPathComponent(location).path
            guard let socket = SocketIdentity(at: path) else { return nil }
            return ContainerTarget(name: name, engine: .docker, endpoint: path, identity: nil, socket: socket)
        }
        let fm = FileManager.default
        // Engines that are installed but not running are listed too, with a hint. Nothing is started.
        var absent: [ContainerTarget] = []
        if !dockerTargets.contains(where: { $0.name == "Docker Desktop" }), fm.fileExists(atPath: "/Applications/Docker.app") {
            absent.append(ContainerTarget(name: "Docker Desktop", engine: .docker,
                                          endpoint: home.appendingPathComponent(".docker/run/docker.sock").path, identity: nil, socket: nil))
        }
        if !dockerTargets.contains(where: { $0.name.hasPrefix("Colima") }),
           fm.fileExists(atPath: home.appendingPathComponent(".colima/default").path) {
            absent.append(ContainerTarget(name: "Colima (default)", engine: .docker,
                                          endpoint: home.appendingPathComponent(".colima/default/docker.sock").path, identity: nil, socket: nil))
        }
        let dockerAll = dockerTargets + absent

        guard let output = try? run("podman", ["system", "connection", "list", "--format", "json"]),
              let connections = try? JSONDecoder().decode([PodmanConnection].self, from: Data(output.utf8)) else {
            return dockerAll
        }
        let machineDirectory = home.appendingPathComponent(".local/share/containers/podman/machine", isDirectory: true)
            .resolvingSymlinksInPath().path + "/"
        let podmanTargets = connections.compactMap { connection -> ContainerTarget? in
            guard connection.IsMachine == true, isLocalPodmanEndpoint(connection.URI),
                  let identity = connection.Identity, identity.hasPrefix("/"),
                  URL(fileURLWithPath: identity).resolvingSymlinksInPath().path.hasPrefix(machineDirectory) else { return nil }
            return ContainerTarget(name: "Podman · " + connection.Name, engine: .podman,
                                   endpoint: connection.URI, identity: identity, socket: nil)
        }
        return dockerAll + podmanTargets
    }

    public enum Reachability: Sendable, Equatable {
        case running
        case notRunning(String)
    }

    /// Read-only liveness check (`version`). Never starts an engine and never contacts a target whose
    /// socket was not found.
    public static func probe(_ target: ContainerTarget) -> Reachability {
        guard target.hasLocalEndpoint else { return .notRunning(target.startHint) }
        do {
            let tool = target.engine == .docker ? "docker" : "podman"
            _ = try run(tool, try connectionArguments(for: target) + ["version", "--format", "{{.Server.Version}}"], timeout: 8)
            return .running
        } catch ContainerError.targetChanged {
            return .notRunning("The engine changed since it was found. Refresh engines.")
        } catch ContainerError.toolMissing(let tool) {
            return .notRunning("\(tool) was not found. Install its command-line tool, then refresh.")
        } catch {
            return .notRunning("Not reachable. " + target.startHint)
        }
    }

    /// Throws unless the target is a real Docker engine (build-cache pruning is Docker-only).
    static func requireDockerPlatform(_ target: ContainerTarget) throws {
        guard target.engine == .docker,
              try run("docker", try dockerHost(for: target) + ["version", "--format", "{{.Server.Platform.Name}}"]).hasPrefix("Docker")
        else { throw ContainerError.unsupportedAction }
    }

    public static func inspect(_ target: ContainerTarget) throws -> ContainerReview {
        switch target.engine {
        case .docker:
            let host = try dockerHost(for: target)
            let usage = try run("docker", host + ["system", "df", "--verbose"])
            let platform = try? run("docker", host + ["version", "--format", "{{.Server.Platform.Name}}"])
            let supported = platform?.hasPrefix("Docker") == true && usage.localizedCaseInsensitiveContains("build cache")
            return ContainerReview(target: target, usageReport: usage, canPruneBuildCache: supported)
        case .podman:
            guard let identity = target.identity, isLocalPodmanEndpoint(target.endpoint) else { throw ContainerError.targetChanged }
            let usage = try run("podman", ["--url", target.endpoint, "--identity", identity, "--ssh", "golang", "system", "df", "--verbose"])
            return ContainerReview(target: target, usageReport: usage, canPruneBuildCache: false)
        }
    }

    public static func pruneBuildCache(_ review: ContainerReview) throws -> String {
        guard review.canPruneBuildCache, review.target.engine == .docker else { throw ContainerError.unsupportedAction }
        let host = try dockerHost(for: review.target)
        guard try run("docker", host + ["version", "--format", "{{.Server.Platform.Name}}"]).hasPrefix("Docker")
        else { throw ContainerError.targetChanged }
        return try run("docker", try dockerHost(for: review.target) + ["builder", "prune", "--force"], timeout: 180)
    }

    static func dockerHost(for target: ContainerTarget) throws -> [String] {
        guard let socket = target.socket, socket == SocketIdentity(at: target.endpoint)
        else { throw ContainerError.targetChanged }
        return ["--host", "unix://" + target.endpoint]
    }

    /// Connection arguments for the target's CLI, rechecked on every call.
    static func connectionArguments(for target: ContainerTarget) throws -> [String] {
        switch target.engine {
        case .docker: return try dockerHost(for: target)
        case .podman:
            guard let identity = target.identity, isLocalPodmanEndpoint(target.endpoint) else { throw ContainerError.targetChanged }
            return ["--url", target.endpoint, "--identity", identity, "--ssh", "golang"]
        }
    }

    static func isLocalPodmanEndpoint(_ endpoint: String) -> Bool {
        guard let url = URLComponents(string: endpoint), url.scheme == "ssh", url.host == "127.0.0.1",
              let port = url.port, (1...65535).contains(port),
              url.user == "core" || url.user == "root",
              url.password == nil, url.query == nil, url.fragment == nil else { return false }
        let path = url.percentEncodedPath
        if path == "/run/podman/podman.sock" { return true }
        let parts = path.split(separator: "/")
        return parts.count == 5 && parts[0] == "run" && parts[1] == "user" &&
            parts[2].allSatisfy(\.isASCII) && parts[2].allSatisfy(\.isNumber) &&
            parts[3] == "podman" && parts[4] == "podman.sock"
    }

    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 10, outputLimit: Int = 128 * 1024) throws -> String {
        let search = ["/opt/homebrew/bin", "/usr/local/bin", FileManager.default.homeDirectoryForCurrentUser.path + "/.docker/bin",
                      "/Applications/Docker.app/Contents/Resources/bin"]
        guard let executable = search.map({ $0 + "/" + tool }).first(where: FileManager.default.isExecutableFile(atPath:))
        else { throw ContainerError.toolMissing(tool) }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }
        let file = temporary.appendingPathComponent("output")
        try Data().write(to: file)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let scrubbedPrefixes = ["DOCKER_", "BUILDX_", "BUILDKIT_", "CONTAINER_", "PODMAN_"]
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !scrubbedPrefixes.contains(where: key.hasPrefix)
        }
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["NO_COLOR"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !process.isRunning else {
            process.terminate()
            throw ContainerError.timeout
        }

        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let data = try reader.read(upToCount: outputLimit) ?? Data()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw ContainerError.toolFailed(tool, message)
        }
        return message
    }
}

private struct PodmanConnection: Decodable {
    let Name: String
    let URI: String
    let Identity: String?
    let IsMachine: Bool?
}

fileprivate struct SocketIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let created: Int
    let createdNanoseconds: Int

    init?(at path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        device = info.st_dev
        inode = info.st_ino
        created = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

enum ContainerError: LocalizedError {
    case targetChanged, unsupportedAction, volumesNotConfirmed, timeout, toolMissing(String), toolFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .targetChanged: "The local engine changed. Refresh engines and review storage again."
        case .unsupportedAction: "This engine does not have a build-cache-only cleanup action in Mac Clean."
        case .volumesNotConfirmed: "Volumes may hold data and need their own confirmation before they can be removed."
        case .timeout: "The container tool timed out. Check that the selected engine is running, then review its storage again."
        case .toolMissing(let tool): "\(tool) was not found. Install the engine’s command-line tool and refresh."
        case .toolFailed(let tool, let output): output.isEmpty ? "\(tool) exited with an error." : output
        }
    }
}
