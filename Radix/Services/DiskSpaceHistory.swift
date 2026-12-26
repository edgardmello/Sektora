import Foundation

/// One lightweight free-space reading for a logical disk. `freeBytes` is the
/// effective free space the volume reports; `importantUsageBytes` is macOS's
/// larger estimate of space available for important writes (it may include
/// purgeable content). The two are intentionally kept distinct.
nonisolated struct DiskSpaceSample: Codable, Hashable, Sendable, Identifiable {
    let diskID: String
    let displayName: String
    let mountPath: String
    let totalBytes: Int64
    let freeBytes: Int64
    let importantUsageBytes: Int64?
    let isInternal: Bool
    let sampledAt: Date

    var id: String { "\(diskID)|\(sampledAt.timeIntervalSince1970)" }
}

/// A raw per-volume reading before logical-disk grouping. Kept separate from
/// `DiskSpaceSample` so the APFS-container collapsing rule is pure and testable
/// without touching real disks.
nonisolated struct VolumeSpaceReading: Hashable, Sendable {
    let volumeUUID: String?
    let name: String
    let mountPath: String
    let totalBytes: Int64
    let freeBytes: Int64
    let importantUsageBytes: Int64?
    let isInternal: Bool
    let isRootFileSystem: Bool
}

nonisolated enum DiskSpaceGrouping {
    static let bootContainerID = "internal-boot-container"

    /// Stable identity for a logical disk.
    ///
    /// The boot APFS container shares its free space between the System volume
    /// (`/`) and the Data volume (`/System/Volumes/Data`). Reporting both would
    /// duplicate the same bytes, so every internal boot-container volume collapses
    /// into a single logical disk. External volumes keep their volume UUID, which
    /// survives disconnect/reconnect even when the mount path or BSD name changes.
    static func diskID(for reading: VolumeSpaceReading) -> String {
        if reading.isInternal
            && (reading.isRootFileSystem
                || reading.mountPath == "/"
                || reading.mountPath.hasPrefix("/System/Volumes/")) {
            return bootContainerID
        }
        if let uuid = reading.volumeUUID, !uuid.isEmpty {
            return "vol:\(uuid)"
        }
        return "path:\(reading.mountPath)"
    }

    /// Collapses raw volume readings into one sample per logical disk. For the
    /// boot container the root filesystem volume is the representative (its name
    /// is the user-facing disk name, e.g. "Macintosh HD"); its free space already
    /// reflects the shared container.
    static func logicalDisks(
        from readings: [VolumeSpaceReading],
        sampledAt: Date
    ) -> [DiskSpaceSample] {
        var grouped: [String: VolumeSpaceReading] = [:]
        for reading in readings {
            let key = diskID(for: reading)
            if let existing = grouped[key] {
                // Prefer the root filesystem as the boot-container representative.
                if reading.isRootFileSystem && !existing.isRootFileSystem {
                    grouped[key] = reading
                }
            } else {
                grouped[key] = reading
            }
        }
        return grouped.values.map { reading in
            DiskSpaceSample(
                diskID: diskID(for: reading),
                displayName: reading.name,
                mountPath: reading.mountPath,
                totalBytes: reading.totalBytes,
                freeBytes: reading.freeBytes,
                importantUsageBytes: reading.importantUsageBytes,
                isInternal: reading.isInternal,
                sampledAt: sampledAt
            )
        }
        .sorted(by: { (a: DiskSpaceSample, b: DiskSpaceSample) -> Bool in
            a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        })
    }
}

/// Bounded, persisted per-disk free-space history. Retention is limited by both
/// sample count and age so the store stays lightweight regardless of uptime.
nonisolated struct DiskSpaceHistoryStore: Codable, Sendable {
    static let maxSamplesPerDisk = 32 * 24 * 12 // 32 days at five-minute intervals
    static let maxAge: TimeInterval = 90 * 24 * 60 * 60

    private(set) var samplesByDisk: [String: [DiskSpaceSample]] = [:]

    var diskIDs: [String] { samplesByDisk.keys.sorted() }

    func history(for diskID: String) -> [DiskSpaceSample] {
        samplesByDisk[diskID] ?? []
    }

    func latest(for diskID: String) -> DiskSpaceSample? {
        history(for: diskID).last
    }

    /// Oldest retained sample — the reference the diagnosis compares against.
    func reference(for diskID: String) -> DiskSpaceSample? {
        history(for: diskID).first
    }

    mutating func record(_ sample: DiskSpaceSample, now: Date = Date()) {
        let id = sample.diskID
        let cutoff = now.addingTimeInterval(-Self.maxAge)
        guard sample.sampledAt >= cutoff else { return }
        let outOfOrder = (samplesByDisk[id]?.last?.sampledAt ?? .distantPast) > sample.sampledAt
        samplesByDisk[id, default: []].append(sample)
        if outOfOrder { samplesByDisk[id]?.sort { $0.sampledAt < $1.sampledAt } }
        if let first = samplesByDisk[id]?.first, first.sampledAt < cutoff {
            samplesByDisk[id]?.removeAll { $0.sampledAt < cutoff }
        }
        let extra = (samplesByDisk[id]?.count ?? 0) - Self.maxSamplesPerDisk
        if extra > 0 { samplesByDisk[id]?.removeFirst(extra) }
    }

    mutating func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.maxAge)
        for (diskID, samples) in samplesByDisk {
            guard (samples.first?.sampledAt ?? .distantPast) < cutoff else { continue }
            let retained = samples.filter({ (s: DiskSpaceSample) -> Bool in s.sampledAt >= cutoff })
            if retained.isEmpty {
                samplesByDisk.removeValue(forKey: diskID)
            } else {
                samplesByDisk[diskID] = retained
            }
        }
    }

    // MARK: Persistence

    static func load(from url: URL) -> DiskSpaceHistoryStore {
        guard let data = try? Data(contentsOf: url) else { return Self() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Self.self, from: data))
            ?? (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}
