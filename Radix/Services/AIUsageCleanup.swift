import Foundation

/// Pure cleanup policy for AI Usage: which measured locations are reclaimable
/// and when trashing must be blocked. This type decides nothing about *how*
/// removal happens — every removal still flows through the shared
/// `TrashSafetyPolicy` and the macOS Trash (recoverable). Nothing is deleted
/// here, and application data is never offered for cleanup.
nonisolated enum AIUsageCleanup {
    /// Categories whose data may be moved to the Trash from AI Usage.
    /// `.appData` holds sessions, projects and settings and is never cleanable.
    nonisolated static func isCleanable(_ category: AIUsageCategory) -> Bool {
        category == .caches || category == .models
    }

    /// Models may not be trashed while their tool is running (the tool can be
    /// reading them mid-inference). Caches are regenerable and may be trashed
    /// even while running, behind an explicit confirmation.
    nonisolated static func blocksWhileRunning(_ category: AIUsageCategory) -> Bool {
        category == .models
    }

    /// Whether a specific location may be trashed right now.
    nonisolated static func canTrash(_ location: AIUsageLocation, toolRunning: Bool) -> Bool {
        isCleanable(location.category) && !(blocksWhileRunning(location.category) && toolRunning)
    }

    /// Revalidate immediately before each move, including later entries in a batch.
    static func canMoveNow(
        _ location: AIUsageLocation,
        processes: () -> [SystemProcessInfo] = SystemProcessList.allProcesses
    ) -> Bool {
        guard blocksWhileRunning(location.category) else { return isCleanable(location.category) }
        guard let tool = AIToolCatalog.tool(id: location.toolID) else { return false }
        let live = processes()
        guard !live.isEmpty else { return false }
        return !live.contains {
            AIToolCatalog.matchesProcess(tool, processName: $0.name, executablePath: $0.executablePath)
        }
    }

    /// Every reclaimable location across all tools (caches + models).
    nonisolated static func reclaimableLocations(of snapshot: AIUsageSnapshot) -> [AIUsageLocation] {
        snapshot.tools.flatMap { tool in
            tool.locations.filter { isCleanable($0.category) }
        }
    }

    /// Total allocated bytes that could be reclaimed (caches + models).
    nonisolated static func reclaimableSize(of snapshot: AIUsageSnapshot) -> Int64 {
        reclaimableLocations(of: snapshot).reduce(0) { $0 + $1.allocatedSize }
    }
}
