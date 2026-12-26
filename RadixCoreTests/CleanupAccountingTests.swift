import Foundation
import Testing
@testable import RadixCore

@MainActor @Suite struct CleanupAccountingTests {
    @Test func movementDoesNotCountAsFreeAndUnrelatedChangesKeepTheirSign() async throws {
        let url = URL(filePath: "/Users/fake/demo.mov")
        let item = CleanItem(url: url, name: "demo.mov", allocatedSize: 8_192, modifiedAt: nil, category: .oldDownloads)
        let disk = VolumeSpaceReading(volumeUUID: "Fake", name: "SSD", mountPath: "/", totalBytes: 50_000_000_000,
                                     freeBytes: 9_000_000_000, importantUsageBytes: nil, isInternal: true, isRootFileSystem: true)
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = CleanModel(codeSignCloneRoot: nil, activityLog: .init(fileURL: home.appendingPathComponent("test.log")),
                               volumeReadings: { [disk] }, swapUsedBytes: { nil })
        model.apply(.init(categories: [.init(id: .oldDownloads, items: [item])], runningBuildTools: [],
                          reclaim: CleanReclaimIndex([url: ItemReclaim(exclusiveBytes: 4096)])))
        #expect(model.diskSummaries.first?.freedBytes == 4096)
        #expect(model.diskSummaries.first?.immediateBytes == 0)
        #expect(model.lowSpaceAlerts.first?.shortfall == 16_000_000_000)
        await model.recordMovedToTrash([url])
        #expect(model.diskSummaries.first?.pendingBytes == 4096)
        #expect(model.diskSummaries.first?.freeBytes == disk.freeBytes)
        #expect(PermanentDeletionReport(freeBefore: 500, freeAfter: 200).freedBytes == -300)
        #expect(CodeSignClonePruneReport(freeBefore: 100, freeAfter: 90).freedBytes == -10)
    }

    @Test func sensitivePathsAreAbsentFromLog() {
        let secret = URL(filePath: "/tmp/profile-A/private-username")
        let lines = CleanupActivityLog.lines(forTrashed: [secret], bytes: 10)
            + CleanupActivityLog.lines(for: PermanentDeletionReport(removed: [secret]))
            + [CleanupActivityLog.line(for: .uv, result: .unavailable)]
        #expect(lines.allSatisfy { !$0.contains("private-username") })
    }

    @Test func relocatedModelsAndDirectOrcaWorkAreProtected() {
        let custom = URL(filePath: "/Users/fake/data/weights")
        let policy = TrashSafetyPolicy(homeDirectory: URL(filePath: "/Users/fake"), mountedVolumeURLs: [],
                                       protectedLocations: [custom])
        for path in [custom.path, custom.path + "/part-001", "/System/Volumes/Data/Users/fake/data",
                     "/Users/fake/orca/untitled/scene.obj"] {
            #expect(policy.blockReason(for: URL(filePath: path)) != nil)
        }
        #expect(policy.blockReason(for: URL(filePath: "/Users/fake/data/photo.png")) == nil)
    }
}

extension CleanupAccountingTests {
    @Test func defaultRecoveryUsesOnlyThePruneEstimate() throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        var item = CleanItem(url: fixture.cache, name: "uv", allocatedSize: 32_768, modifiedAt: nil,
                             category: .packageCaches, cleanupCommand: .uv)
        let executor = fixture.executor()
        item.nativePreview = executor.preview(item, command: .uv)
        try #require(item.nativePreview != nil)
        let index = CleanReclaimIndex([fixture.cache: ItemReclaim(exclusiveBytes: 16_384)])
        #expect(index.recovery([item]).isPartial)
        #expect(index.recovery([item]).bytes == 0)
        item.pruneFreedBytes = 4096
        #expect(index.recovery([item, item]).bytes == 4096)
        let model = CleanModel(codeSignCloneRoot: nil, volumeReadings: { [] }, swapUsedBytes: { nil })
        model.apply(.init(categories: [.init(id: .packageCaches, items: [item])], runningBuildTools: [], reclaim: index))
        #expect(model.estimatedSize(for: .packageCaches) == 4096)
        #expect(model.completeCacheEstimate(item) == 16_384)
    }
}

extension CleanupAccountingTests {
    @Test func logDoesNotWriteThroughLinks() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("keep")
        let log = CleanupActivityLog(fileURL: home.appendingPathComponent("test.log"))
        let original = Data("preserved".utf8)
        try original.write(to: file)
        try FileManager.default.createSymbolicLink(at: log.fileURL, withDestinationURL: file)
        await log.append(["test"])
        #expect(try Data(contentsOf: file) == original)
        try FileManager.default.removeItem(at: log.fileURL)
        try FileManager.default.linkItem(at: file, to: log.fileURL)
        await log.append(["test"])
        #expect(try Data(contentsOf: file) == original)
    }
}
