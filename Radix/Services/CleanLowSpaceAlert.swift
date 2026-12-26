import Foundation

/// A disk holding cleanable items that is below its low-space threshold, with
/// what would help most there.
nonisolated struct CleanLowSpaceAlert: Hashable, Sendable, Identifiable {
    struct Gain: Hashable, Sendable {
        let url: URL
        let name: String
        let freedBytes: Int64
    }

    let disk: CleanDiskSummary
    /// The disk's biggest freed-space estimates, largest first.
    let gains: [Gain]
    /// Swap in use, set only for the boot disk and only from `swapNoticeBytes`.
    let swapUsedBytes: Int64?

    var shortfall: Int64 = 0
    var id: String { disk.diskID }

    static let maxGains = 3
    static let swapNoticeBytes: Int64 = 1_000_000_000

    /// One alert per summarized disk whose free space is below its configured threshold.
    static func alerts(
        for summaries: [CleanDiskSummary],
        items: [CleanItem],
        readings: [VolumeSpaceReading],
        settings: LowSpaceAlertSettings,
        swapUsedBytes: () -> Int64?,
        freedSize: (CleanItem) -> Int64
    ) -> [CleanLowSpaceAlert] {
        guard settings.isEnabled else { return [] }
        let low = summaries.filter { summary in
            guard let threshold = settings.threshold(forInternal: summary.isInternal, diskID: summary.diskID), threshold > 0 else { return false }
            return summary.freeBytes < threshold
        }
        guard !low.isEmpty else { return [] }
        let lowIDs = Set(low.map(\.diskID))
        var gainsByDisk: [String: [Gain]] = [:]
        for item in items {
            guard let reading = CleanDiskSummary.disk(forPath: item.url.path, in: readings) else { continue }
            let diskID = DiskSpaceGrouping.diskID(for: reading)
            guard lowIDs.contains(diskID) else { continue }
            let freed = freedSize(item)
            if freed > 0 { gainsByDisk[diskID, default: []].append(Gain(url: item.url, name: item.name, freedBytes: freed)) }
        }
        let swap = lowIDs.contains(DiskSpaceGrouping.bootContainerID)
            ? swapUsedBytes().flatMap { $0 >= swapNoticeBytes ? $0 : nil }
            : nil
        return low.map { disk in
            CleanLowSpaceAlert(
                disk: disk,
                gains: Array((gainsByDisk[disk.diskID] ?? []).sorted { $0.freedBytes > $1.freedBytes }.prefix(maxGains)),
                swapUsedBytes: disk.diskID == DiskSpaceGrouping.bootContainerID ? swap : nil,
                shortfall: max(0, (settings.threshold(forInternal: disk.isInternal, diskID: disk.diskID) ?? 0)
                    - disk.freeBytes - disk.immediateBytes)
            )
        }
    }
}
