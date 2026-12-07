import Foundation
import Testing
@testable import MacCleanCore

/// Recorded engine output shapes: Docker prints JSON lines, Podman prints arrays.
struct ContainerInventoryTests {
    let dockerImages = """
    {"Containers":"N/A","ID":"sha256:aaaaaaaaaaaa1111","Repository":"<none>","Tag":"<none>","Size":"120MB"}
    {"Containers":"N/A","ID":"sha256:bbbbbbbbbbbb2222","Repository":"nginx","Tag":"latest","Size":"1.5GB"}
    {"Containers":"N/A","ID":"sha256:cccccccccccc3333","Repository":"redis","Tag":"7","Size":"40.2MB"}
    """
    let dockerContainers = """
    {"ID":"run1","Image":"nginx:latest","Names":"web","State":"running","Status":"Up 2 hours"}
    {"ID":"old1","Image":"sha256:dddddddddddd4444","Names":"old","State":"exited","Status":"Exited (0) 3 days ago","Labels":"mac-clean-test=1"}
    """
    let dockerVolumes = """
    {"Driver":"local","Name":"pgdata","Labels":""}
    """
    let dockerDF = """
    {"Active":"1","Reclaimable":"160MB (10%)","Size":"1.66GB","TotalCount":"3","Type":"Images"}
    {"Active":"0","Reclaimable":"2.1GB","Size":"2.1GB","TotalCount":"14","Type":"Build Cache"}
    """

    @Test func dockerInventoryKeepsRunningAndInUseItemsOut() {
        let report = ContainerInventory.parse(target: .placeholder(engine: .docker), images: dockerImages,
                                              containers: dockerContainers, danglingVolumes: dockerVolumes, systemDF: dockerDF)
        let byCategory = Dictionary(grouping: report.resources, by: \.category)
        #expect(report.runningContainers == 1)
        #expect(byCategory[.stoppedContainer]?.map(\.id) == ["old1"])
        #expect(byCategory[.stoppedContainer]?.first?.labels["mac-clean-test"] == "1")
        #expect(byCategory[.danglingImage]?.map(\.id) == ["sha256:aaaaaaaaaaaa1111"])
        #expect(byCategory[.unusedImage]?.map(\.name) == ["redis:7"])          // nginx is used by a running container
        #expect(byCategory[.unusedVolume]?.map(\.id) == ["pgdata"])
        #expect(byCategory[.buildCache]?.first?.bytes == 2_100_000_000)
        #expect(byCategory[.danglingImage]?.first?.bytes == 120_000_000)
    }

    @Test func podmanArraysParse() {
        let images = #"[{"Id":"eeee5555eeee5555","RepoTags":null,"Dangling":true,"Size":2048,"Labels":{"mac-clean-test":"1"}},{"Id":"ffff6666ffff6666","RepoTags":["localhost/app:1"],"Dangling":false,"Size":4096}]"#
        let containers = #"[{"Id":"c1","Image":"localhost/app:1","ImageID":"ffff6666ffff6666","Names":["app"],"State":"exited"}]"#
        let df = #"[{"Type":"Images","Total":2,"Active":1,"RawSize":6144,"RawReclaimable":2048,"Reclaimable":"2.048kB (33%)"}]"#
        let report = ContainerInventory.parse(target: .placeholder(engine: .podman), images: images, containers: containers,
                                              danglingVolumes: "[]", systemDF: df)
        #expect(report.resources.filter { $0.category == .danglingImage }.map(\.id) == ["eeee5555eeee5555"])
        #expect(report.resources.filter { $0.category == .unusedImage }.isEmpty)   // used by the stopped container
        #expect(report.resources.filter { $0.category == .stoppedContainer }.map(\.name) == ["app"])
        #expect(report.resources.contains { $0.category == .buildCache } == false)
        #expect(report.usage.first?.reclaimable == "2.048kB (33%)")
    }

    @Test func removalCommandsUseArgumentArraysWithoutForce() {
        let report = ContainerInventory.parse(target: .placeholder(engine: .docker), images: dockerImages,
                                              containers: dockerContainers, danglingVolumes: dockerVolumes, systemDF: dockerDF)
        let safe = report.resources.filter(\.category.isSafe)
        let commands = ContainerInventory.removalCommands(for: safe, engine: .docker)
        #expect(commands.map(\.arguments) == [
            ["rm", "--", "old1"],
            ["rmi", "--", "sha256:aaaaaaaaaaaa1111"],
            ["builder", "prune", "--force"],
        ])
        #expect(!safe.contains { $0.category == .unusedVolume || $0.category == .unusedImage })
        let volumes = ContainerInventory.removalCommands(for: report.resources.filter { $0.category == .unusedVolume }, engine: .docker)
        #expect(volumes.map(\.arguments) == [["volume", "rm", "--", "pgdata"]])
        #expect(ContainerInventory.removalCommands(for: safe, engine: .podman).allSatisfy { $0.arguments.first != "builder" })
        #expect(!ContainerInventory.isSafeIdentifier("--all"))
        #expect(!ContainerInventory.isSafeIdentifier("a b"))
    }

    @Test func sizesParse() {
        #expect(ContainerInventory.parseSize("1.5GB") == 1_500_000_000)
        #expect(ContainerInventory.parseSize("512kB") == 512_000)
        #expect(ContainerInventory.parseSize("0B") == 0)
        #expect(ContainerInventory.parseSize("160MB (10%)") == 160_000_000)
        #expect(ContainerInventory.parseSize("n/a") == nil)
    }
}
