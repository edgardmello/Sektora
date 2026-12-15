import Foundation

/// Reads free space for every mounted volume using Foundation volume resource
/// values. Independent of the full scan engine: it only asks the filesystem for
/// capacity metadata, never traverses file trees.
nonisolated enum VolumeSpaceSampler {
    static let resourceKeys: [URLResourceKey] = [
        .volumeUUIDStringKey,
        .volumeNameKey,
        .volumeTotalCapacityKey,
        .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey,
        .volumeIsInternalKey,
        .volumeIsRootFileSystemKey,
    ]

    static func readings(fileManager: FileManager = .default) -> [VolumeSpaceReading] {
        let urls = fileManager.mountedVolumeURLs(
            includingResourceValuesForKeys: resourceKeys,
            options: [.skipHiddenVolumes]
        ) ?? []

        var readings: [VolumeSpaceReading] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(resourceKeys)),
                  let total = values.volumeTotalCapacity,
                  let available = values.volumeAvailableCapacity else {
                continue
            }
            let mountPath = url.path
            let name = values.volumeName ?? mountPath
            readings.append(
                VolumeSpaceReading(
                    volumeUUID: values.volumeUUIDString,
                    name: name,
                    mountPath: mountPath,
                    totalBytes: Int64(total),
                    freeBytes: Int64(available),
                    importantUsageBytes: values.volumeAvailableCapacityForImportantUsage,
                    isInternal: values.volumeIsInternal ?? false,
                    isRootFileSystem: values.volumeIsRootFileSystem ?? (mountPath == "/")
                )
            )
        }
        return readings
    }

    static func samples(at date: Date = Date()) -> [DiskSpaceSample] {
        DiskSpaceGrouping.logicalDisks(from: readings(), sampledAt: date)
    }
}
