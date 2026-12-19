import Foundation
import Testing

@testable import RadixCore

@MainActor
@Suite
struct CleanLowSpaceAlertTests {
    private static func reading(
        _ name: String, at mountPath: String, uuid: String, free: Int64, isInternal: Bool = true, root: Bool = false
    ) -> VolumeSpaceReading {
        VolumeSpaceReading(
            volumeUUID: uuid, name: name, mountPath: mountPath, totalBytes: 500_000_000_000,
            freeBytes: free, importantUsageBytes: nil, isInternal: isInternal, isRootFileSystem: root
        )
    }

    private static func readings(bootFree: Int64, externalFree: Int64 = 1_000_000_000) -> [VolumeSpaceReading] {
        [
            reading("Macintosh HD", at: "/", uuid: "SYS", free: bootFree, root: true),
            reading("edgard", at: "/Volumes/edgard", uuid: "EXT", free: externalFree, isInternal: false),
        ]
    }

    private static func item(_ path: String, _ category: CleanCategoryID = .oldDownloads) -> CleanItem {
        let url = URL(fileURLWithPath: path)
        return CleanItem(url: url, name: url.lastPathComponent, allocatedSize: 1, modifiedAt: nil, category: category)
    }

    private static let items = [
        item("/Users/me/Downloads/small.dmg"),
        item("/Users/me/Downloads/big.dmg"),
        item("/Users/me/Downloads/medium.dmg"),
        item("/Users/me/Downloads/large.dmg"),
        item("/Users/me/Downloads/shared.dmg"),
        item("/Volumes/edgard/Downloads/huge.zip"),
        item("/Users/me/Library/Containers/com.docker.docker/Data/vms", .dockerData),
    ]

    private static let reclaim = CleanReclaimIndex([
        URL(fileURLWithPath: "/Users/me/Downloads/small.dmg"): ItemReclaim(exclusiveBytes: 1_000),
        URL(fileURLWithPath: "/Users/me/Downloads/big.dmg"): ItemReclaim(exclusiveBytes: 9_000),
        URL(fileURLWithPath: "/Users/me/Downloads/medium.dmg"): ItemReclaim(exclusiveBytes: 4_000),
        URL(fileURLWithPath: "/Users/me/Downloads/large.dmg"): ItemReclaim(exclusiveBytes: 7_000),
        URL(fileURLWithPath: "/Users/me/Downloads/shared.dmg"): ItemReclaim(exclusiveBytes: 0),
        URL(fileURLWithPath: "/Volumes/edgard/Downloads/huge.zip"): ItemReclaim(exclusiveBytes: 50_000),
        URL(fileURLWithPath: "/Users/me/Library/Containers/com.docker.docker/Data/vms"): ItemReclaim(exclusiveBytes: 99_000),
    ])

    private func model(
        bootFree: Int64,
        externalFree: Int64 = 1_000_000_000,
        settings: LowSpaceAlertSettings = .defaults,
        swap: Int64? = nil
    ) -> CleanModel {
        let readings = Self.readings(bootFree: bootFree, externalFree: externalFree)
        let model = CleanModel(
            codeSignCloneRoot: nil,
            volumeReadings: { readings },
            alertSettings: { settings },
            swapUsedBytes: { swap }
        )
        model.apply(CleanScanResult(
            categories: [
                CleanCategoryResult(id: .oldDownloads, items: Array(Self.items.dropLast())),
                CleanCategoryResult(id: .dockerData, items: [Self.items.last!]),
            ],
            runningBuildTools: [],
            reclaim: Self.reclaim
        ))
        return model
    }

    @Test
    func diskBelowThresholdListsItsThreeBiggestGains() throws {
        let alerts = model(bootFree: 6_280_000_000).lowSpaceAlerts
        let alert = try #require(alerts.first)
        #expect(alerts.count == 1)
        #expect(alert.disk.diskID == DiskSpaceGrouping.bootContainerID)
        #expect(alert.disk.freeBytes == 6_280_000_000)
        #expect(alert.gains.map(\.name) == ["big.dmg", "large.dmg", "medium.dmg"])
        #expect(alert.gains.map(\.freedBytes) == [9_000, 7_000, 4_000])
    }

    @Test
    func diskAtOrAboveThresholdHasNoAlert() {
        #expect(model(bootFree: 25_000_000_000).lowSpaceAlerts.isEmpty)
        #expect(model(bootFree: 80_000_000_000).lowSpaceAlerts.isEmpty)
    }

    @Test
    func disabledAlertsShowNothing() {
        var settings = LowSpaceAlertSettings.defaults
        settings.isEnabled = false
        #expect(model(bootFree: 1_000_000_000, settings: settings, swap: 5_000_000_000).lowSpaceAlerts.isEmpty)
    }

    @Test
    func externalDiskAlertsOnlyWithAThreshold() throws {
        // Default settings: external disks have no threshold, even when nearly full.
        #expect(model(bootFree: 80_000_000_000, externalFree: 1_000).lowSpaceAlerts.isEmpty)

        var settings = LowSpaceAlertSettings.defaults
        settings.externalThresholdBytes = 10_000_000_000
        let alert = try #require(
            model(bootFree: 80_000_000_000, externalFree: 1_000, settings: settings, swap: 5_000_000_000)
                .lowSpaceAlerts.first
        )
        #expect(alert.disk.diskID == "vol:EXT")
        #expect(alert.gains.map(\.name) == ["huge.zip"])
        #expect(alert.swapUsedBytes == nil)
    }

    @Test
    func swapShowsOnlyOnTheBootDiskFromOneGigabyte() {
        #expect(model(bootFree: 1_000_000_000, swap: 1_000_000_000).lowSpaceAlerts.first?.swapUsedBytes == 1_000_000_000)
        #expect(model(bootFree: 1_000_000_000, swap: 999_999_999).lowSpaceAlerts.first?.swapUsedBytes == nil)
        #expect(model(bootFree: 1_000_000_000, swap: nil).lowSpaceAlerts.first?.swapUsedBytes == nil)
    }

    @Test
    func removingItemsRefreshesTheGains() throws {
        let model = model(bootFree: 1_000_000_000)
        model.removeItems([URL(fileURLWithPath: "/Users/me/Downloads/big.dmg")])
        let alert = try #require(model.lowSpaceAlerts.first)
        #expect(alert.gains.map(\.name) == ["large.dmg", "medium.dmg", "small.dmg"])
    }

    @Test
    func swapReaderReturnsAValue() {
        #expect(SwapUsage.usedBytes() != nil)
    }
}
