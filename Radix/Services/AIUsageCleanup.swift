import Foundation

/// Categories describe inventory. Only catalogued, reproducible cache roots
/// qualify for removal, even if an older scan calls a mixed root a cache.
nonisolated enum AIUsageCleanup {
    static func isCleanable(_ category: AIUsageCategory) -> Bool { category == .caches }

    static func canTrash(_ location: AIUsageLocation, toolRunning: Bool) -> Bool {
        guard !location.isIncomplete, !toolRunning, isCleanable(location.category),
              ["claude", "cursor", "chatgpt"].contains(location.toolID),
              let tool = AIToolCatalog.tool(id: location.toolID) else { return false }
        return tool.locations.contains {
            $0.category == .caches && location.url.path.hasSuffix("/" + $0.path)
        }
    }

    static func canMoveNow(
        _ location: AIUsageLocation,
        processes: () -> [SystemProcessInfo] = SystemProcessList.allProcesses
    ) -> Bool {
        guard canTrash(location, toolRunning: false),
              let tool = AIToolCatalog.tool(id: location.toolID) else { return false }
        let live = processes()
        return !live.isEmpty && !live.contains {
            AIToolCatalog.matchesProcess(tool, processName: $0.name, executablePath: $0.executablePath)
        }
    }

    static func reclaimableLocations(of snapshot: AIUsageSnapshot) -> [AIUsageLocation] {
        snapshot.tools.flatMap { tool in
            tool.locations.filter { $0.preview != nil && $0.toolID == tool.id && canTrash($0, toolRunning: tool.isRunning) }
        }
    }

    static func reclaimableSize(of snapshot: AIUsageSnapshot) -> Int64 {
        snapshot.reclaim.reclaimableBytes(for: reclaimableLocations(of: snapshot).map(\.url))
    }
}
