import Foundation

/// Free-space trend for one logical disk, derived from the local history.
nonisolated struct DiskSpaceTrend: Identifiable, Equatable, Sendable {
    let diskID: String
    let displayName: String
    let mountPath: String
    let isInternal: Bool
    let totalBytes: Int64
    let currentFreeBytes: Int64
    let currentImportantUsageBytes: Int64?
    /// Oldest retained sample — the reference the change is measured against.
    let referenceFreeBytes: Int64?
    let referenceDate: Date?
    let hasHistory: Bool

    var id: String { diskID }

    /// Current free minus reference free. Negative means space was lost.
    var deltaBytes: Int64? {
        guard let referenceFreeBytes else { return nil }
        return currentFreeBytes - referenceFreeBytes
    }

    /// Bytes lost since the reference (positive when the disk filled up).
    var lostBytes: Int64? {
        guard let deltaBytes else { return nil }
        return -deltaBytes
    }
}

nonisolated enum DiskSpaceTrendBuilder {
    static func trend(for diskID: String, history: [DiskSpaceSample]) -> DiskSpaceTrend? {
        let samples = history.sorted(by: { (a: DiskSpaceSample, b: DiskSpaceSample) -> Bool in
            a.sampledAt < b.sampledAt
        })
        guard let current = samples.last else { return nil }
        let reference = samples.first
        let hasHistory = samples.count > 1 && reference?.sampledAt != current.sampledAt
        return DiskSpaceTrend(
            diskID: diskID,
            displayName: current.displayName,
            mountPath: current.mountPath,
            isInternal: current.isInternal,
            totalBytes: current.totalBytes,
            currentFreeBytes: current.freeBytes,
            currentImportantUsageBytes: current.importantUsageBytes,
            referenceFreeBytes: hasHistory ? reference?.freeBytes : nil,
            referenceDate: hasHistory ? reference?.sampledAt : nil,
            hasHistory: hasHistory
        )
    }
}

/// The "what explains the drop" highlights, derived from an existing scan
/// comparison. Folder growth comes from the comparison's aggregate change tree;
/// new files (including recent Downloads) come from its evidence rows. Folders
/// that were inaccessible in the baseline are surfaced as *unknown growth* via
/// the coverage's before-warning count — never as "previously zero".
nonisolated struct DiskChangeHighlights: Equatable, Sendable {
    var topGrownFolders: [ScanComparisonAggregateChange]
    var topAddedFiles: [ScanComparisonRow]
    var recentDownloads: [ScanComparisonRow]
    var unknownGrowthCount: Int
    var hasComparison: Bool

    static let empty = DiskChangeHighlights(
        topGrownFolders: [], topAddedFiles: [], recentDownloads: [],
        unknownGrowthCount: 0, hasComparison: false
    )
}

nonisolated enum DiskChangeHighlightsBuilder {
    static func build(
        from comparison: ScanComparison?,
        downloadsPath: String?,
        limit: Int = 8
    ) -> DiskChangeHighlights {
        guard let comparison else { return .empty }

        // Folders that grew: aggregate directory nodes with a positive net delta.
        var grownFolders: [ScanComparisonAggregateChange] = []
        for node in comparison.changeTree.nodesByPath.values {
            if node.isDirectory && node.allocatedDelta > 0 {
                grownFolders.append(node)
            }
        }
        let sortedGrown = grownFolders.sorted(by: { (a: ScanComparisonAggregateChange, b: ScanComparisonAggregateChange) -> Bool in
            a.allocatedDelta > b.allocatedDelta
        })

        // New files from the non-overlapping evidence rows.
        var addedFiles: [ScanComparisonRow] = []
        for row in comparison.rows where !row.isDirectory && row.kind == .added {
            addedFiles.append(row)
        }
        let sortedAdded = addedFiles.sorted(by: { (a: ScanComparisonRow, b: ScanComparisonRow) -> Bool in
            (a.afterAllocatedSize ?? 0) > (b.afterAllocatedSize ?? 0)
        })

        var recentDownloads: [ScanComparisonRow] = []
        if let downloadsPath, !downloadsPath.isEmpty {
            for row in sortedAdded where isPath(row.fileURL?.path ?? row.relativePath, containedIn: downloadsPath) {
                recentDownloads.append(row)
            }
            recentDownloads = recentDownloads.sorted(by: { (a: ScanComparisonRow, b: ScanComparisonRow) -> Bool in
                (a.lastModified ?? .distantPast) > (b.lastModified ?? .distantPast)
            })
        }

        return DiskChangeHighlights(
            topGrownFolders: Array(sortedGrown.prefix(limit)),
            topAddedFiles: Array(sortedAdded.prefix(limit)),
            recentDownloads: Array(recentDownloads.prefix(limit)),
            unknownGrowthCount: comparison.coverage.beforeWarningCount,
            hasComparison: true
        )
    }

    private static func isPath(_ path: String, containedIn root: String) -> Bool {
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        guard !normalizedRoot.isEmpty else { return false }
        return path == normalizedRoot || path.hasPrefix(normalizedRoot + "/")
    }
}
