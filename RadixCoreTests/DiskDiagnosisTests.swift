import Foundation
import Testing

@testable import RadixCore

struct DiskDiagnosisTests {
    private let gb: Int64 = 1_000_000_000

    private func sample(
        diskID: String,
        name: String = "Macintosh HD",
        mountPath: String = "/",
        total: Int64 = 494_400_000_000,
        free: Int64,
        important: Int64? = nil,
        internal isInternal: Bool = true,
        at date: Date
    ) -> DiskSpaceSample {
        DiskSpaceSample(
            diskID: diskID,
            displayName: name,
            mountPath: mountPath,
            totalBytes: total,
            freeBytes: free,
            importantUsageBytes: important,
            isInternal: isInternal,
            sampledAt: date
        )
    }

    // MARK: APFS container grouping & external identity

    @Test
    func bootContainerSystemAndDataCollapseToOneDisk() {
        let system = VolumeSpaceReading(
            volumeUUID: "SYS-UUID", name: "Macintosh HD", mountPath: "/",
            totalBytes: 494 * gb, freeBytes: 13 * gb, importantUsageBytes: 20 * gb,
            isInternal: true, isRootFileSystem: true
        )
        let data = VolumeSpaceReading(
            volumeUUID: "DATA-UUID", name: "Macintosh HD - Data", mountPath: "/System/Volumes/Data",
            totalBytes: 494 * gb, freeBytes: 13 * gb, importantUsageBytes: 20 * gb,
            isInternal: true, isRootFileSystem: false
        )
        let disks = DiskSpaceGrouping.logicalDisks(from: [system, data], sampledAt: Date())
        #expect(disks.count == 1)
        #expect(disks.first?.diskID == "internal-boot-container")
        // Representative is the root volume, so the shared free space is counted once.
        #expect(disks.first?.displayName == "Macintosh HD")
        #expect(disks.first?.freeBytes == 13 * gb)
    }

    @Test
    func externalDiskKeepsStableIdentityAcrossReconnect() {
        let first = VolumeSpaceReading(
            volumeUUID: "EDGARD-UUID", name: "edgard", mountPath: "/Volumes/edgard",
            totalBytes: 2_000 * gb, freeBytes: 19 * gb, importantUsageBytes: nil,
            isInternal: false, isRootFileSystem: false
        )
        // Reconnected under a different mount path (e.g. "edgard 1").
        let second = VolumeSpaceReading(
            volumeUUID: "EDGARD-UUID", name: "edgard", mountPath: "/Volumes/edgard 1",
            totalBytes: 2_000 * gb, freeBytes: 18 * gb, importantUsageBytes: nil,
            isInternal: false, isRootFileSystem: false
        )
        #expect(DiskSpaceGrouping.diskID(for: first) == DiskSpaceGrouping.diskID(for: second))
        #expect(DiskSpaceGrouping.diskID(for: first) == "vol:EDGARD-UUID")
    }

    // MARK: History retention

    @Test
    func historyRetentionIsBoundedByCountAndAge() {
        var store = DiskSpaceHistoryStore()
        let now = Date()
        // Older than the retention window — must be pruned.
        store.record(sample(diskID: "d", free: 50 * gb, at: now.addingTimeInterval(-200 * 24 * 3600)), now: now)
        for i in 0..<(DiskSpaceHistoryStore.maxSamplesPerDisk + 50) {
            store.record(sample(diskID: "d", free: Int64(i) * gb, at: now.addingTimeInterval(Double(i))), now: now)
        }
        let history = store.history(for: "d")
        #expect(history.count <= DiskSpaceHistoryStore.maxSamplesPerDisk)
        #expect(history.allSatisfy { $0.sampledAt >= now.addingTimeInterval(-DiskSpaceHistoryStore.maxAge) })
    }

    // MARK: Trend (the real motivating drop)

    @Test
    func trendReportsLostSpaceAndReferenceDate() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_764_000_000) // ~29/11/2026
        let currentDate = referenceDate.addingTimeInterval(6 * 24 * 3600) // ~05/12/2026
        let history = [
            sample(diskID: "internal-boot-container", free: 34_300_000_000, important: 40 * gb, at: referenceDate),
            sample(diskID: "internal-boot-container", free: 13_200_000_000, important: 18 * gb, at: currentDate),
        ]
        let trend = try #require(DiskSpaceTrendBuilder.trend(for: "internal-boot-container", history: history))
        #expect(trend.hasHistory)
        #expect(trend.currentFreeBytes == 13_200_000_000)
        #expect(trend.referenceFreeBytes == 34_300_000_000)
        #expect(trend.referenceDate == referenceDate)
        #expect(trend.deltaBytes == -21_100_000_000)
        #expect(trend.lostBytes == 21_100_000_000)
        // Effective free vs important-usage estimate stay distinct.
        #expect(trend.currentFreeBytes != trend.currentImportantUsageBytes)
    }

    @Test
    func firstUseWithoutReferenceHasClearNoHistoryState() throws {
        let trend = try #require(DiskSpaceTrendBuilder.trend(
            for: "d",
            history: [sample(diskID: "d", free: 30 * gb, at: Date())]
        ))
        #expect(trend.hasHistory == false)
        #expect(trend.referenceFreeBytes == nil)
        #expect(trend.referenceDate == nil)
        #expect(trend.deltaBytes == nil)
        #expect(trend.lostBytes == nil)
    }

    // MARK: Change highlights (8 new videos + inaccessible OrbStack)

    @Test
    func highlightsSurfaceNewDownloadsAndUnknownGrowth() async throws {
        let root = "/Users/test"
        let downloads = "\(root)/Downloads"
        let caches = "\(root)/Caches"
        let videoDate = Date(timeIntervalSince1970: 1_764_900_000)

        // Baseline: Downloads exists with one old file; Caches holds 2 GB.
        // OrbStack was inaccessible in the baseline (permission denied).
        let oldFile = makeTestFileNode(id: "\(downloads)/old.bin", name: "old.bin", size: 1)
        let beforeDownloads = makeTestDirectoryNode(id: downloads, name: "Downloads", children: [oldFile])
        let beforeCacheFile = makeTestFileNode(id: "\(caches)/cache.bin", name: "cache.bin", size: 2 * gb)
        let beforeCaches = makeTestDirectoryNode(id: caches, name: "Caches", children: [beforeCacheFile])
        let beforeRoot = makeTestDirectoryNode(id: root, name: "test", children: [beforeDownloads, beforeCaches])
        let beforeStore = FileTreeStore(root: beforeRoot, childrenByID: [
            root: [beforeDownloads, beforeCaches],
            downloads: [oldFile],
            caches: [beforeCacheFile],
        ])
        let before = makeTestSnapshot(
            target: ScanTarget(url: URL(filePath: root)),
            root: beforeRoot,
            store: beforeStore,
            warnings: [ScanWarning(path: "\(root)/.orbstack", message: "Permission denied", category: .permissionDenied)]
        )

        // Now: eight new videos in Downloads (7.1 GB) and Caches grown to 9 GB.
        var videos: [FileNodeRecord] = []
        for i in 0..<8 {
            videos.append(makeTestFileNode(
                id: "\(downloads)/video\(i).mp4", name: "video\(i).mp4",
                size: 887_500_000, lastModified: videoDate.addingTimeInterval(Double(i))
            ))
        }
        let afterDownloads = makeTestDirectoryNode(id: downloads, name: "Downloads", children: [oldFile] + videos)
        let afterCacheFile = makeTestFileNode(id: "\(caches)/cache.bin", name: "cache.bin", size: 9 * gb)
        let afterCaches = makeTestDirectoryNode(id: caches, name: "Caches", children: [afterCacheFile])
        let afterRoot = makeTestDirectoryNode(id: root, name: "test", children: [afterDownloads, afterCaches])
        let afterStore = FileTreeStore(root: afterRoot, childrenByID: [
            root: [afterDownloads, afterCaches],
            downloads: [oldFile] + videos,
            caches: [afterCacheFile],
        ])
        let after = makeTestSnapshot(
            target: ScanTarget(url: URL(filePath: root)),
            root: afterRoot,
            store: afterStore
        )

        let comparison = try await ScanComparisonService().compare(before: before, after: after)
        let highlights = DiskChangeHighlightsBuilder.build(from: comparison, downloadsPath: downloads)
        #expect(highlights.hasComparison)
        #expect(highlights.recentDownloads.count == 8)
        #expect(highlights.topAddedFiles.count == 8)
        #expect(highlights.topGrownFolders.contains(where: { $0.name == "Caches" }))
        // OrbStack was inaccessible in the baseline: growth unknown, never zero.
        #expect(highlights.unknownGrowthCount == 1)
        #expect(!highlights.topAddedFiles.contains(where: { $0.relativePath.contains(".orbstack") }))
        let downloadsTotal = highlights.recentDownloads.reduce(Int64(0)) { $0 + ($1.afterAllocatedSize ?? 0) }
        #expect(downloadsTotal == 7_100_000_000)
    }

    @Test
    func highlightsWithoutComparisonAreEmpty() {
        let highlights = DiskChangeHighlightsBuilder.build(from: nil, downloadsPath: "/Users/test/Downloads")
        #expect(highlights.hasComparison == false)
        #expect(highlights.topAddedFiles.isEmpty)
        #expect(highlights.unknownGrowthCount == 0)
    }

    // MARK: Alert edge trigger

    @Test
    func alertFiresOnCrossingAndDoesNotRepeatWhileLow() {
        let settings = LowSpaceAlertSettings.defaults // internal 25 GB
        var state = LowSpaceAlertState()
        let disk = "internal-boot-container"
        func decide(_ freeGB: Int64) -> LowSpaceAlertDecision {
            LowSpaceAlertEvaluator.evaluate(
                diskID: disk, freeBytes: freeGB * gb, isInternal: true,
                settings: settings, state: &state
            )
        }
        #expect(decide(30) == .idle)        // above threshold
        #expect(decide(24) == .fire)        // crosses below -> fire once
        #expect(decide(20) == .suppressed)  // still below -> no repeat
        #expect(decide(13) == .suppressed)  // still below -> no repeat
        #expect(decide(30) == .recovered)   // back above -> re-arm
        #expect(decide(24) == .fire)        // crosses again -> fire again
    }

    @Test
    func externalDiskHasNoAlertUntilConfigured() {
        var state = LowSpaceAlertState()
        let settings = LowSpaceAlertSettings.defaults // external threshold nil
        #expect(LowSpaceAlertEvaluator.evaluate(
            diskID: "vol:EDGARD", freeBytes: 5 * gb, isInternal: false,
            settings: settings, state: &state
        ) == .disabled)
    }

    // MARK: Model driven by simulated samples (no real disk filled)

    @MainActor
    @Test
    func modelIngestSimulatedDropFiresAlertOnceAndTracksExternalIndependently() throws {
        let suite = "DiskDiagnosisTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskDiagnosisTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = DiskDiagnosisModel(directoryURL: directory, defaults: defaults, sampler: { [] })
        var alerted: [String] = []
        model.onAlert = { alerted.append($0) }

        let internalID = "internal-boot-container"
        let externalID = "vol:EDGARD-UUID"
        let t0 = Date(timeIntervalSince1970: 1_764_000_000)
        func step(_ freeInternal: Int64, _ freeExternal: Int64, at date: Date) {
            model.ingest([
                self.sample(diskID: internalID, free: freeInternal, at: date),
                self.sample(diskID: externalID, name: "edgard", mountPath: "/Volumes/edgard",
                            total: 2_000 * self.gb, free: freeExternal, internal: false, at: date),
            ], now: date)
        }

        step(30 * gb, 40 * gb, at: t0)                       // both healthy
        step(24 * gb, 40 * gb, at: t0.addingTimeInterval(3600))   // internal crosses 25 GB
        step(13 * gb, 19 * gb, at: t0.addingTimeInterval(7200))   // internal still low; external low but no alert
        #expect(alerted == [internalID])                     // fired exactly once, internal only

        let internalTrend = try #require(model.trend(for: internalID))
        #expect(internalTrend.lostBytes == 17 * gb)          // 30 -> 13
        let externalTrend = try #require(model.trend(for: externalID))
        #expect(externalTrend.lostBytes == 21 * gb)          // 40 -> 19, independent history
        #expect(externalTrend.isInternal == false)

        // Recovery re-arms; a later crossing fires again.
        step(40 * gb, 40 * gb, at: t0.addingTimeInterval(10_800))
        step(20 * gb, 40 * gb, at: t0.addingTimeInterval(14_400))
        #expect(alerted == [internalID, internalID])
    }
}
