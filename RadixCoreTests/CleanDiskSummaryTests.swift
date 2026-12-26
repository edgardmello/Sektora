import Foundation
import Testing

@testable import RadixCore

@MainActor
@Suite
struct CleanDiskSummaryTests {
    private nonisolated static func reading(
        _ name: String, at mountPath: String, uuid: String? = nil, free: Int64,
        isInternal: Bool = true, root: Bool = false
    ) -> VolumeSpaceReading {
        VolumeSpaceReading(
            volumeUUID: uuid, name: name, mountPath: mountPath, totalBytes: 1_000_000,
            freeBytes: free, importantUsageBytes: nil, isInternal: isInternal, isRootFileSystem: root
        )
    }

    private nonisolated static let readings = [
        reading("Data", at: "/System/Volumes/Data", uuid: "DATA", free: 5_000),
        reading("Macintosh HD", at: "/", uuid: "SYS", free: 5_000, root: true),
        reading("edgard", at: "/Volumes/edgard", uuid: "EXT", free: 70_000, isInternal: false),
    ]

    private func diskID(_ path: String) -> String? {
        CleanDiskSummary.disk(forPath: path, in: Self.readings).map(DiskSpaceGrouping.diskID(for:))
    }

    @Test
    func bootPathsLandOnTheBootContainer() {
        for path in ["/Users/me/Library/Caches/x", "/private/var/folders/ab/x", "/System/Volumes/Data/Users/me"] {
            #expect(diskID(path) == "internal-boot-container")
        }
        #expect(CleanDiskSummary.disk(forPath: "/System/Volumes/Data/Users/me", in: Self.readings)?.mountPath == "/System/Volumes/Data")
    }

    @Test
    func externalPathsMatchOnlyWholeComponents() {
        #expect(diskID("/Volumes/edgard/Dev/node_modules") == "vol:EXT")
        #expect(diskID("/Volumes/edgard") == "vol:EXT")
        #expect(diskID("/Volumes/edgardX/Dev") == nil)
        #expect(diskID("/System/Volumes/Data/Volumes/edgard/Dev") == "vol:EXT")
        #expect(diskID("/System/Volumes/Data/Volumes/offline/Dev") == nil)
        #expect(CleanDiskSummary.disk(forPath: "/Volumes/edgard/Dev", in: Self.readings.filter(\.isInternal)) == nil)
    }

    @Test
    func noReadingMatchesWithoutARootVolume() {
        let external = Self.readings.filter { $0.mountPath.hasPrefix("/Volumes/") }
        #expect(CleanDiskSummary.disk(forPath: "/Users/me/x", in: external) == nil)
        #expect(CleanDiskSummary.disk(forPath: "/Volumes/edgardX/x", in: external) == nil)
        #expect(CleanDiskSummary.disk(forPath: "/Users/me/x", in: []) == nil)
    }

    @Test
    func modelSummarizesEachDiskWithCleanableItems() throws {
        func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
        let boot = url("/Users/me/Downloads/a.dmg")
        let bootTwo = url("/Users/me/Downloads/b.dmg")
        let external = url("/Volumes/edgard/Downloads/c.zip")
        let docker = url("/Users/me/Library/Containers/com.docker.docker/Data/vms")
        func item(_ url: URL, _ category: CleanCategoryID, size: Int64) -> CleanItem {
            CleanItem(url: url, name: url.lastPathComponent, allocatedSize: size, modifiedAt: nil, category: category)
        }
        let index = CleanReclaimIndex([
            boot: ItemReclaim(exclusiveBytes: 1_000),
            bootTwo: ItemReclaim(exclusiveBytes: 400),
            external: ItemReclaim(exclusiveBytes: 3_000),
            docker: ItemReclaim(exclusiveBytes: 9_000),
        ])
        let model = CleanModel(codeSignCloneRoot: nil, volumeReadings: { Self.readings })
        #expect(model.diskSummaries.isEmpty)
        model.apply(CleanScanResult(categories: [
            CleanCategoryResult(id: .oldDownloads, items: [
                item(boot, .oldDownloads, size: 1_000), item(bootTwo, .oldDownloads, size: 500),
                item(external, .oldDownloads, size: 3_000),
            ]),
            CleanCategoryResult(id: .dockerData, items: [item(docker, .dockerData, size: 9_000)]),
        ], runningBuildTools: [], reclaim: index))

        let summaries = model.diskSummaries
        #expect(summaries.map(\.diskID) == ["internal-boot-container", "vol:EXT"])
        let bootDisk = try #require(summaries.first)
        #expect(bootDisk.name == "Macintosh HD")
        #expect(bootDisk.isInternal)
        #expect(bootDisk.freeBytes == 5_000)
        #expect(bootDisk.listedBytes == 1_500)
        #expect(bootDisk.freedBytes == 1_400)
        #expect(bootDisk.freeAfterBytes == 6_400)
        let externalDisk = try #require(summaries.last)
        #expect(externalDisk.name == "edgard")
        #expect(!externalDisk.isInternal)
        #expect(externalDisk.freedBytes == 3_000)
        #expect(externalDisk.freeAfterBytes == 73_000)

        model.removeItems([external, bootTwo])
        #expect(model.diskSummaries.map(\.diskID) == ["internal-boot-container"])
        #expect(model.diskSummaries.first?.freedBytes == 1_000)
        #expect(model.diskSummaries.first?.freeAfterBytes == 6_000)
    }

    @Test
    func overlappingSelectionsAndOfflineDisksDoNotInflateTheInternalEstimate() throws {
        let items = ["/Users/a/cache", "/Users/a/cache/child", "/System/Volumes/Data/Users/a/cache",
                     "/Volumes/offline/cache"].map { path in
            CleanItem(url: URL(filePath: path), name: "cache", allocatedSize: 100,
                      modifiedAt: nil, category: .oldDownloads)
        }
        let disks = CleanDiskSummary.summaries(for: items, readings: Self.readings) { Int64($0.count * 30) }
        let disk = try #require(disks.first)
        #expect(disks.count == 1)
        #expect(disk.diskID == DiskSpaceGrouping.bootContainerID)
        #expect(disk.listedBytes == 100)
        #expect(disk.freedBytes == 30)
    }

    @Test
    func dockerOnlyDiskIsNotSummarized() {
        let docker = URL(fileURLWithPath: "/Volumes/edgard/Docker/vms")
        let model = CleanModel(codeSignCloneRoot: nil, volumeReadings: { Self.readings })
        model.apply(CleanScanResult(categories: [
            CleanCategoryResult(id: .dockerData, items: [
                CleanItem(url: docker, name: "vms", allocatedSize: 9_000, modifiedAt: nil, category: .dockerData),
            ]),
        ], runningBuildTools: [], reclaim: CleanReclaimIndex([docker: ItemReclaim(exclusiveBytes: 9_000)])))
        #expect(model.diskSummaries.isEmpty)
    }
}
