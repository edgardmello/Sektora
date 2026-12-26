import Foundation
import Testing

@testable import RadixCore

@Suite("AI Usage cleanup policy")
struct AIUsageCleanupTests {
    private func location(_ category: AIUsageCategory, size: Int64) -> AIUsageLocation {
        AIUsageLocation(
            toolID: "claude",
            url: URL(filePath: "/Users/t/Library/Application Support/Claude/GPUCache"),
            category: category,
            allocatedSize: size,
            fileCount: 1
        )
    }

    private func snapshot() -> AIUsageSnapshot {
        let definition = AIToolCatalog.tool(id: "claude")!
        let usage = AIToolUsage(
            definition: definition,
            locations: [location(.caches, size: 100), location(.models, size: 200), location(.appData, size: 300)],
            processes: []
        )
        return AIUsageSnapshot(tools: [usage], scannedAt: Date())
    }

    @Test
    func testOnlyCachesAreCleanable() {
        #expect(AIUsageCleanup.isCleanable(.caches))
        #expect(!AIUsageCleanup.isCleanable(.models))
        #expect(!AIUsageCleanup.isCleanable(.appData))
    }

    @Test
    func testCanTrashRespectsCategoryAndRunningState() {
        let caches = location(.caches, size: 100)
        let models = location(.models, size: 200)
        let appData = location(.appData, size: 300)
        // Even a known cache is unavailable while in use.
        #expect(!AIUsageCleanup.canTrash(caches, toolRunning: true))
        #expect(AIUsageCleanup.canTrash(caches, toolRunning: false))
        // Local models stay protected while offline.
        #expect(!AIUsageCleanup.canTrash(models, toolRunning: true))
        #expect(!AIUsageCleanup.canTrash(models, toolRunning: false))
        // Application data is never cleanable.
        #expect(!AIUsageCleanup.canTrash(appData, toolRunning: false))
    }

    @Test
    func testUnverifiedSnapshotContributesNothing() {
        let snap = snapshot()
        #expect(AIUsageCleanup.reclaimableSize(of: snap) == 0)
        #expect(AIUsageCleanup.reclaimableLocations(of: snap).isEmpty)
        #expect(AIUsageCleanup.reclaimableSize(of: AIUsageSnapshot(tools: [], scannedAt: Date())) == 0)
    }
}

extension AIUsageCleanupTests {
    @Test @MainActor func aiCacheRecoveryRequiresAllHardLinksAndNeverIncludesCustomModels() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let support = home.appending(path: "Library/Application Support/Claude")
        let gpu = support.appending(path: "GPUCache")
        let code = support.appending(path: "Code Cache")
        for folder in [gpu, code] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let first = gpu.appending(path: "data")
        try Data(repeating: 12, count: 8_192).write(to: first)
        try FileManager.default.linkItem(at: first, to: code.appending(path: "link"))
        let allocated = try #require(first.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize)
        let scan = try await AIUsageScanner.scan(home: home, processes: [], environment: [:])
        #expect(AIUsageCleanup.reclaimableSize(of: scan) == allocated)
        #expect(scan.tools.first?.locations.first { $0.url.path == support.path }?.fileCount == 2)
        let model = AIUsageModel(scanner: { scan })
        model.refresh()
        try await waitUntil("Synthetic inventory") { !model.isScanning }
        model.selectAllCaches()
        #expect(model.selectedLocations.count == 2)
        #expect(model.selectedRecovery.bytes == allocated)
        model.toggleSelection(try #require(model.selectedLocations.first?.url))
        #expect(model.selectedRecovery.bytes == 0)
        #expect(model.selectedSize >= allocated)
        let updated = AIUsageModel.merging(tools: [:], mcp: [], cpuPercents: [:], into: scan)
        #expect(AIUsageCleanup.reclaimableSize(of: updated) == allocated)
        let withModel = try await AIUsageScanner.scan(home: home, processes: [], environment: [:], customPaths: [gpu])
        #expect(withModel.totalAllocatedSize == scan.totalAllocatedSize)
        #expect(AIUsageCleanup.reclaimableSize(of: withModel) == 0)
        #expect(!AIUsageCleanup.reclaimableLocations(of: withModel).contains { $0.url.path == gpu.path })
        let alias = home.appending(path: "portable")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: gpu)
        let throughAlias = try await AIUsageScanner.scan(home: home, processes: [], environment: [:], customPaths: [alias])
        #expect(throughAlias.isIncomplete)
        #expect(!AIUsageCleanup.reclaimableLocations(of: throughAlias).contains { $0.url.path == gpu.path })
    }
}
