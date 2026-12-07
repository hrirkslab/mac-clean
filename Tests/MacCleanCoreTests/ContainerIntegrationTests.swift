import Foundation
import Testing
@testable import MacCleanCore

/// Runs only when a Docker engine is already reachable; otherwise it returns immediately. It builds one
/// throwaway image and container labelled `com.macclean.test=1`, and acts only on those exact IDs.
/// It never starts an engine and never touches any other resource.
struct ContainerIntegrationTests {
    static let label = "com.macclean.test"

    @Test func removesOnlyLabelledThrowawayContainerAndImageByID() throws {
        guard let target = ContainerCleanup.targets().first(where: {
            $0.engine == .docker && ContainerCleanup.probe($0) == .running
        }) else { return }   // no engine: skip cleanly

        func docker(_ arguments: [String], timeout: TimeInterval = 120) throws -> String {
            try ContainerCleanup.run("docker", try ContainerCleanup.connectionArguments(for: target) + arguments, timeout: timeout)
        }

        let tag = "macclean-test:" + UUID().uuidString.prefix(8).lowercased()
        let context = FileManager.default.temporaryDirectory.appendingPathComponent("macclean-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: context) }
        try "FROM scratch\nLABEL \(Self.label)=1\nCOPY marker /marker\n".write(to: context.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
        try UUID().uuidString.write(to: context.appendingPathComponent("marker"), atomically: true, encoding: .utf8)

        // Build a labelled image; the output of -q is its ID.
        let imageID = try docker(["build", "-q", "--label", "\(Self.label)=1", "-t", tag, context.path]).split(separator: "\n").last.map(String.init) ?? ""
        #expect(imageID.hasPrefix("sha256:"))
        func isOurs(_ kind: String, _ reference: String) -> Bool {
            let value = try? docker([kind, "inspect", "--format", "{{index .Config.Labels \"\(Self.label)\"}}", "--", reference])
            return value == "1"
        }
        guard isOurs("image", imageID) else { Issue.record("built image is not labelled"); return }
        let containerID = try docker(["create", "--label", "\(Self.label)=1", tag, "/marker"])
        defer {   // best-effort cleanup of exactly our own, label-checked resources
            if isOurs("container", containerID) { _ = try? docker(["rm", "--", containerID]) }
            if isOurs("image", imageID) { _ = try? docker(["rmi", "--", imageID]) }
        }

        let before = try ContainerInventory.inspect(target)
        let ours = before.resources.filter { $0.category == .stoppedContainer && $0.labels[Self.label] == "1" && $0.id == containerID }
        #expect(ours.count == 1)
        // The image is held by our stopped container, so it must not be offered as unused yet.
        #expect(!before.resources.contains { $0.category != .stoppedContainer && $0.id == imageID })

        let first = try ContainerInventory.remove(ours, from: before)
        #expect(first.removed == 1 && first.failures.isEmpty)
        let between = try ContainerInventory.inspect(target)
        #expect(!between.resources.contains { $0.id == containerID })

        // Now the image is unused; remove exactly it (identified by ID and label, not by anything else).
        let image = between.resources.filter { $0.id == imageID && $0.category == .unusedImage && isOurs("image", $0.id) }
        #expect(image.count == 1)
        let second = try ContainerInventory.remove(image, from: between)
        #expect(second.removed == 1 && second.failures.isEmpty)
        #expect(!(second.after ?? between).resources.contains { $0.id == imageID })
    }
}
