import Foundation

/// Free space on one disk that holds cleanable items, and what cleaning them frees there.
nonisolated struct CleanDiskSummary: Hashable, Sendable, Identifiable {
    let diskID: String
    let name: String
    let freeBytes: Int64
    let isInternal: Bool
    /// Listed size of the disk's cleanable items.
    let listedBytes: Int64
    /// Estimated space cleaning the disk's cleanable items frees.
    let freedBytes: Int64

    var id: String { diskID }
    var freeAfterBytes: Int64 { freeBytes + freedBytes }

    /// The reading whose mount path is the longest whole-component prefix of `path`.
    static func disk(forPath path: String, in readings: [VolumeSpaceReading]) -> VolumeSpaceReading? {
        readings
            .filter { reading in
                let mount = reading.mountPath.hasSuffix("/") ? reading.mountPath : reading.mountPath + "/"
                return path == reading.mountPath || path.hasPrefix(mount)
            }
            .max { $0.mountPath.count < $1.mountPath.count }
    }

    /// One summary per disk holding at least one of `items`, boot container first,
    /// then by name. Items on no known disk are left out.
    static func summaries(
        for items: [CleanItem],
        readings: [VolumeSpaceReading],
        freedSize: ([CleanItem]) -> Int64
    ) -> [CleanDiskSummary] {
        // `sampledAt` is required by `logicalDisks` but unused here.
        let disks = Dictionary(
            DiskSpaceGrouping.logicalDisks(from: readings, sampledAt: .distantPast).map { ($0.diskID, $0) }
        ) { first, _ in first }
        let itemsByDisk = Dictionary(grouping: items) { item in
            disk(forPath: item.url.path, in: readings).map(DiskSpaceGrouping.diskID(for:))
        }
        return itemsByDisk.compactMap { diskID, items -> CleanDiskSummary? in
            guard let diskID, let disk = disks[diskID] else { return nil }
            return CleanDiskSummary(
                diskID: diskID, name: disk.displayName, freeBytes: disk.freeBytes, isInternal: disk.isInternal,
                listedBytes: items.reduce(0) { $0 + $1.allocatedSize }, freedBytes: freedSize(items)
            )
        }
        .sorted { lhs, rhs in
            let boot = DiskSpaceGrouping.bootContainerID
            let lhsBoot = lhs.diskID == boot, rhsBoot = rhs.diskID == boot
            if lhsBoot != rhsBoot { return lhsBoot }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
