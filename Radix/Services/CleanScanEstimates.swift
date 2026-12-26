import Foundation

extension CleanItem {
    nonisolated var isCleanable: Bool {
        switch decision {
        case .native: nativePreview != nil
        case .unknown, .protectedData: false
        case .review, .trash, .permanent: true
        }
    }
}

extension CleanCategoryID {
    nonisolated var hasEstimate: Bool { self != .dockerData && self != .localSnapshots }
}

extension CleanReclaimIndex {
    /// The default uv action is prune. The entire cache is only an alternative
    /// in the item's own confirmation, never part of the default forecast.
    nonisolated func recovery(_ items: some Sequence<CleanItem>) -> (bytes: Int64, isPartial: Bool) {
        let eligible = items.filter { $0.category.hasEstimate && $0.isCleanable }
        guard eligible.contains(where: { $0.cleanupCommand == .uv }) else {
            return estimate(for: eligible.map(\.url))
        }
        let distinct = Self.nonOverlapping(eligible, url: \.url)
        var total = estimate(for: distinct.filter { $0.cleanupCommand != .uv }.map(\.url))
        for item in distinct where item.cleanupCommand == .uv {
            if let pruned = item.pruneFreedBytes {
                total.bytes = ScanIntegerMath.saturatingAdd(total.bytes, pruned)
            } else {
                total.isPartial = true
            }
        }
        return total
    }

    nonisolated func shownSize(_ items: [CleanItem]) -> Int64 {
        items.lazy.filter { !$0.category.hasEstimate }.reduce(recovery(items).bytes) {
            ScanIntegerMath.saturatingAdd($0, $1.allocatedSize)
        }
    }
}

/// Grouping and selection estimates are computed on the scan worker before
/// publishing a complete inventory, using a single capacity snapshot.
nonisolated struct CleanScanEstimates: Sendable {
    var suggestion: (category: CleanCategoryID, bytes: Int64)?
    var categories: [CleanCategoryID: Int64] = [:]
    var risks: [CleanRisk: Int64] = [:]
    var disks: [CleanDiskSummary] = []
    var alerts: [CleanLowSpaceAlert] = []

    init(_ visible: [CleanCategoryResult], reclaim: CleanReclaimIndex, readings: [VolumeSpaceReading],
         swap: Int64?, settings: LowSpaceAlertSettings, recentlyTrashed: [URL] = []) {
        func disk(for url: URL) -> String? {
            CleanDiskSummary.disk(forPath: url.path, in: readings).map(DiskSpaceGrouping.diskID(for:))
        }
        for category in visible {
            let estimate = reclaim.recovery(category.items)
            categories[category.id] = estimate.bytes
            guard [.browserCaches, .packageCaches, .buildArtifacts].contains(category.id),
                  !estimate.isPartial, estimate.bytes > (suggestion?.bytes ?? 0),
                  category.items.allSatisfy({ !$0.isCleanable || $0.preview != nil || $0.nativePreview != nil })
            else { continue }
            suggestion = (category.id, estimate.bytes)
        }
        for (risk, group) in Dictionary(grouping: visible, by: \.risk) {
            let items = group.flatMap(\.items)
            if !items.isEmpty { risks[risk] = reclaim.shownSize(items) }
        }
        guard !readings.isEmpty else { return }
        let cleanable = visible.flatMap(\.items).filter(\.isCleanable)
        let byDisk = Dictionary(grouping: cleanable) { disk(for: $0.url) }
        let pending = Dictionary(grouping: recentlyTrashed + cleanable.filter { $0.category == .trash }.map(\.url), by: disk(for:))
        var summaries = CleanDiskSummary.summaries(for: cleanable, readings: readings, freedSize: { reclaim.recovery($0).bytes })
        var alertDisks: [CleanDiskSummary] = []
        for sample in DiskSpaceGrouping.logicalDisks(from: readings, sampledAt: .distantPast) {
            guard !byDisk.keys.contains(sample.diskID) else { continue }
            let summary = CleanDiskSummary(diskID: sample.diskID, name: sample.displayName, freeBytes: sample.freeBytes,
                                           isInternal: sample.isInternal, listedBytes: 0, freedBytes: 0)
            if pending[sample.diskID] != nil { summaries.append(summary) } else { alertDisks.append(summary) }
        }
        for index in summaries.indices {
            let id = summaries[index].diskID
            let items = byDisk[id] ?? []
            let trash = pending[id] ?? []
            summaries[index].immediateBytes = reclaim.recovery(items.filter { $0.decision == .native || $0.category == .browserCodeSignClones }).bytes
            summaries[index].pendingBytes = reclaim.reclaimableBytes(for: trash)
            summaries[index].isPartial = reclaim.recovery(items).isPartial || reclaim.isPartial(for: trash)
        }
        disks = summaries
        alerts = CleanLowSpaceAlert.alerts(
            for: summaries + alertDisks, items: cleanable, readings: readings, settings: settings,
            swapUsedBytes: { swap }, freedSize: { reclaim.recovery([$0]).bytes }
        )
    }
}
