import Foundation
import Testing
@testable import MacCleanCore

/// Selection, safety and wording logic with canned CLI output. No engine is contacted.
struct ContainerPruneTests {
    let images = """
    {"ID":"sha256:aaaaaaaaaaaa1111aaaaaaaaaaaa1111","Repository":"<none>","Tag":"<none>","Size":"120MB"}
    {"ID":"sha256:bbbbbbbbbbbb2222bbbbbbbbbbbb2222","Repository":"nginx","Tag":"latest","Size":"1.5GB"}
    {"ID":"sha256:bbbbbbbbbbbb2222bbbbbbbbbbbb2222","Repository":"nginx","Tag":"stable","Size":"1.5GB"}
    {"ID":"sha256:cccccccccccc3333cccccccccccc3333","Repository":"redis","Tag":"7","Size":"40MB"}
    {"ID":"sha256:eeeeeeeeeeee5555eeeeeeeeeeee5555","Repository":"library/alpine","Tag":"3","Size":"8MB"}
    """
    let containers = """
    {"ID":"run1","Image":"nginx","Names":"web","State":"running","Status":"Up 2 hours","Size":"1MB (virtual 1.5GB)"}
    {"ID":"old1","Image":"sha256:dddddddddddd4444","Names":"old","State":"exited","Status":"Exited (0) 3 days ago","Size":"2MB (virtual 9MB)"}
    {"ID":"odd1","Image":"x","Names":"odd","State":"paused","Status":"Paused"}
    {"ID":"new1","Image":"x","Names":"new","State":"created","Status":"Created"}
    """
    let volumes = #"{"Driver":"local","Name":"pgdata"}"#
    let df = #"{"Type":"Build Cache","Size":"2.1GB","Reclaimable":"2.1GB"}"#

    func report(inUse: [String] = [], volumeSizes: [String: Int64] = [:]) -> ContainerInventoryReport {
        ContainerInventory.parse(target: .placeholder(engine: .docker), images: images, containers: containers,
                                 danglingVolumes: volumes, systemDF: df, containerImageIDs: inUse, volumeSizes: volumeSizes)
    }

    @Test func implicitLatestAndMultiTagImagesCountAsInUse() {
        // "nginx" (no tag) used by a running container keeps both nginx tags out; one entry per image ID.
        let names = report().resources.filter { $0.category == .unusedImage }.map(\.name)
        #expect(names.sorted() == ["library/alpine:3", "redis:7"])
    }

    @Test func containerImageIDsFromInspectKeepImagesOutEvenWhenNamesDoNotMatch() {
        // Short and full IDs both match by prefix; images used by stopped containers are in use too.
        let result = report(inUse: ["sha256:cccccccccccc3333", "eeeeeeeeeeee5555eeeeeeeeeeee5555"])
        #expect(result.resources.filter { $0.category == .unusedImage }.isEmpty)
        #expect(result.resources.filter { $0.category == .danglingImage }.count == 1)
        // A dangling image that a container uses is not offered either.
        let held = report(inUse: ["aaaaaaaaaaaa1111aaaaaaaaaaaa1111"])
        #expect(held.resources.filter { $0.category == .danglingImage }.isEmpty)
    }

    @Test func onlyStoppedContainersAreOffered() {
        let stopped = report().resources.filter { $0.category == .stoppedContainer }
        #expect(stopped.map(\.id).sorted() == ["new1", "old1"])    // running and paused are left alone
        #expect(report().runningContainers == 2)
        #expect(stopped.first { $0.id == "old1" }?.bytes == 2_000_000)
    }

    @Test func pruneAllSafeNeverIncludesVolumesOrTaggedImages() {
        let all = report()
        let safe = ContainerPrunePlanner.safeResources(in: all)
        #expect(!safe.isEmpty)
        #expect(safe.allSatisfy { [.danglingImage, .stoppedContainer, .buildCache].contains($0.category) })
        #expect(all.resources.contains { $0.category == .unusedVolume })
        #expect(all.resources.contains { $0.category == .unusedImage })
    }

    @Test func volumesNeedSeparateConfirmationEnforcedInCode() throws {
        let volume = try #require(report().resources.first { $0.category == .unusedVolume })
        let all = report()
        // Rejected before any engine is contacted.
        #expect(throws: ContainerError.self) {
            _ = try ContainerInventory.remove([volume], from: all)
        }
        #expect(throws: ContainerError.self) {
            _ = try ContainerInventory.remove(all.resources, from: all)
        }
        #expect(throws: Never.self) { try ContainerInventory.validate(ContainerPrunePlanner.safeResources(in: all), volumesConfirmed: false) }
        #expect(throws: Never.self) { try ContainerInventory.validate([volume], volumesConfirmed: true) }
    }

    @Test func volumeSizesAreReadWhenAvailable() {
        let verbose = #"{"Images":[],"Volumes":[{"Name":"pgdata","Size":"1.2GB","Links":"0"},{"Name":"x","Size":"N/A"}]}"#
        let sizes = ContainerInventory.volumeSizes(verbose)
        #expect(sizes == ["pgdata": 1_200_000_000])
        let volume = report(volumeSizes: sizes).resources.first { $0.category == .unusedVolume }
        #expect(volume?.bytes == 1_200_000_000)
        #expect(ContainerInventory.volumeSizes("not json").isEmpty)
    }

    @Test func removalCommandsAreOnePerIDAndNeverForceOrSystemPrune() {
        let all = report()
        let commands = ContainerInventory.removalCommands(for: all.resources, engine: .docker).map(\.arguments)
        #expect(commands.contains(["rm", "--", "old1"]))
        #expect(commands.contains(["rm", "--", "new1"]))
        #expect(commands.contains(["volume", "rm", "--", "pgdata"]))
        #expect(commands.contains(["builder", "prune", "--force"]))
        #expect(commands.allSatisfy { !$0.contains("-f") && !$0.contains("--all") && !$0.contains("-a") && $0.first != "system" })
        #expect(commands.filter { $0.first == "rmi" }.allSatisfy { $0.count == 3 })
        // Running or paused containers are never in the removable list, so never get an rm command.
        #expect(!commands.contains(["rm", "--", "run1"]) && !commands.contains(["rm", "--", "odd1"]))
    }

    @Test func confirmationListingTruncatesPastFifteen() {
        let lines = (1...20).map { "item \($0)" }
        let text = ContainerPrunePlanner.listing(lines)
        #expect(text.split(separator: "\n").count == 16)
        #expect(text.hasSuffix("…and 5 more"))
        #expect(ContainerPrunePlanner.listing(["a", "b"]) == "• a\n• b")
    }

    @Test func reclaimableTotalsAndLines() {
        let all = report()
        let stopped = all.resources.filter { $0.category == .stoppedContainer }
        #expect(ContainerPrunePlanner.reclaimable(stopped).isPartial)           // "new1" has no size
        #expect(ContainerPrunePlanner.sizeText(stopped).hasPrefix("at least"))
        let dangling = all.resources.filter { $0.category == .danglingImage }
        #expect(!ContainerPrunePlanner.reclaimable(dangling).isPartial)
        #expect(ContainerPrunePlanner.reclaimable(dangling).bytes == 120_000_000)
        let line = ContainerPrunePlanner.line(for: dangling[0])
        #expect(line.hasPrefix("Dangling image ·") && line.contains("aaaaaaaaaaaa"))
    }

    @Test func absentEngineIsReportedNotRunningWithoutStartingAnything() {
        let target = ContainerTarget.placeholder(engine: .docker)
        #expect(!target.hasLocalEndpoint)
        guard case .notRunning(let hint) = ContainerCleanup.probe(target) else { Issue.record("expected not running"); return }
        #expect(hint.contains("Docker Desktop"))
    }

    @Test func twoTagUnusedImageIsRemovedTagByTagAndCountedOnce() {
        let twoTags = """
        {"ID":"sha256:ffffffffffff6666ffffffffffff6666","Repository":"app","Tag":"1","Size":"10MB"}
        {"ID":"sha256:ffffffffffff6666ffffffffffff6666","Repository":"app","Tag":"2","Size":"10MB"}
        """
        let r = ContainerInventory.parse(target: .placeholder(engine: .docker), images: twoTags, containers: "",
                                         danglingVolumes: "", systemDF: "")
        let image = r.resources.first { $0.category == .unusedImage }
        #expect(image?.tags == ["app:1", "app:2"])
        let commands = ContainerInventory.removalCommands(for: r.resources, engine: .docker)
        #expect(commands.map(\.arguments) == [["rmi", "--", "app:1"], ["rmi", "--", "app:2"]])
        #expect(commands.map(\.completesResource) == [false, true])
        #expect(commands.allSatisfy { !$0.arguments.contains("-f") && !$0.arguments.contains("--force") })
    }

    @Test func buildCacheReclaimedSpaceIsParsedFromOutput() {
        #expect(ContainerInventory.reclaimedSpace(in: "Deleted build cache objects:\nabc\nTotal reclaimed space: 1.2GB") == 1_200_000_000)
        #expect(ContainerInventory.reclaimedSpace(in: "Total reclaimed space: 512kB\n") == 512_000)
        #expect(ContainerInventory.reclaimedSpace(in: "Total reclaimed space: 0B") == 0)
        #expect(ContainerInventory.reclaimedSpace(in: "nothing useful") == nil)
        let cache = ContainerResource(category: .buildCache, id: "build-cache", name: "Build cache", detail: "", bytes: 2_000_000_000, labels: [:])
        #expect(ContainerPrunePlanner.line(for: cache).contains("up to"))
    }
}
