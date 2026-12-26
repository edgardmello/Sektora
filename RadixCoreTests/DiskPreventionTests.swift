import Foundation
import Testing
@testable import RadixCore

@Suite("Disk pressure prevention")
struct DiskPreventionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let gb: Int64 = 1_000_000_000

    func sample(_ free: Int64, _ time: Date) -> DiskSpaceSample {
        DiskSpaceSample(diskID: DiskSpaceGrouping.bootContainerID, displayName: "Test", mountPath: "/",
                        totalBytes: 100 * gb, freeBytes: free * gb, importantUsageBytes: nil,
                        isInternal: true, sampledAt: time)
    }

    @Test @MainActor func alertEscalatesOnceAcrossRestartAndRearms() throws {
        let suite = "Test.disk.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var count = 0
        for (offset, free) in [30, 24, 9, 8, 30, 9].enumerated() {
            let model = DiskDiagnosisModel(directoryURL: dir, defaults: defaults, sampler: { [] })
            model.onAlert = { _ in count += 1 }
            let date = now.addingTimeInterval(Double(offset * 300))
            model.ingest([sample(Int64(free), date)], now: date)
            #expect(count == [0, 1, 2, 2, 2, 3][offset])
        }
    }

    @Test func thirtyDaysAtFiveMinuteIntervalsSurviveReload() throws {
        var store = DiskSpaceHistoryStore()
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "history.json")
        for offset in 0...(30 * 24 * 12) {
            let time = now.addingTimeInterval(Double(offset * 300))
            store.record(sample(40, time), now: time)
        }
        try store.save(to: url)
        let restored = DiskSpaceHistoryStore.load(from: url)
        #expect(restored.reference(for: DiskSpaceGrouping.bootContainerID)?.sampledAt == now)
        #expect(restored.latest(for: DiskSpaceGrouping.bootContainerID)?.sampledAt == now.addingTimeInterval(30 * 86400))
    }
}

extension DiskPreventionTests {
    @Test func migratesOldSettingsAndMutesOnlyOneDisk() throws {
        let old = Data(#"{"isEnabled":true,"internalThresholdBytes":30000000000}"#.utf8)
        var settings = try JSONDecoder().decode(LowSpaceAlertSettings.self, from: old)
        #expect(settings.internalThresholdBytes == 30 * gb)
        #expect(settings.criticalThresholdBytes == 10 * gb)
        settings.criticalThresholdBytes = 7 * gb
        settings.mutedDiskIDs = ["quiet"]
        var state = try JSONDecoder().decode(LowSpaceAlertState.self, from: Data(#"{"belowByDisk":{"test":true}}"#.utf8))
        func decide(_ id: String, _ free: Int64) -> LowSpaceAlertDecision {
            LowSpaceAlertEvaluator.evaluate(diskID: id, freeBytes: free * gb, isInternal: true,
                                            settings: settings, state: &state)
        }
        #expect(decide("test", 10) == .suppressed)
        #expect(decide("test", 6) == .critical)
        #expect(decide("quiet", 1) == .disabled)
        settings.isEnabled = false
        #expect(decide("other", 5) == .disabled)
    }

    @Test func growthIsDistinctFromRecentBytesAndHasBoundedDailyHistory() throws {
        var history = FolderGrowthHistory()
        func add(_ day: Double, _ bytes: Int64, partial: Bool = false) {
            let date = now.addingTimeInterval(day * 86400)
            history.record([FolderMeasurement(diskID: "vol:A", relativePath: "Demo", date: date,
                                              bytes: bytes, recentBytes: 77, partial: partial)], now: date)
        }
        add(0, 100)
        #expect(history.changes(diskID: "vol:A", start: now, now: now).first?.growth == nil)
        for day in 1...40 {
            for offset in 0..<4 {
                add(Double(day) + Double(offset) / 24, 100 + Int64(day))
            }
        }
        let end = now.addingTimeInterval(40 * 86400)
        for days in [7, 30] {
            let result = try #require(history.changes(diskID: "vol:A", start: end.addingTimeInterval(-Double(days * 86400)), now: end).first)
            #expect(result.growth == Int64(days))
            #expect(result.current.recentBytes == 77)
            #expect(!result.hasGap)
        }
        #expect(history.records.values.first?.count ?? 0 <= 72)
        #expect(history.changes(diskID: "vol:B", start: now, now: end).isEmpty)
        add(44, 222, partial: true)
        let partial = try #require(history.changes(diskID: "vol:A", start: end, now: end.addingTimeInterval(4 * 86400)).first)
        #expect(partial.growth == nil && partial.hasGap)
    }

    @Test func approvedFoldersResumeWithinBudgetAndAvoidAliases() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let approved = root.appending(path: "orca", directoryHint: .isDirectory)
        let project = approved.appending(path: "workspaces/Repo/branch", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data().write(to: project.appending(path: ".git"))
        for i in 0..<4 {
            try Data(repeating: 0, count: 16384).write(to: project.appending(path: "test-\(i).bin"))
        }
        let outside = root.appending(path: "outside.txt")
        try Data(repeating: 0, count: 524288).write(to: outside)
        try FileManager.default.createSymbolicLink(at: project.appending(path: "alias"), withDestinationURL: outside)
        let sampler = FolderGrowthSampler()
        let date = Date()
        let volumes = [sample(30, date)]
        let first = await sampler.sample(roots: [approved, project], disks: volumes, now: date, limit: 1)
        #expect(first.pending && first.rows.isEmpty)
        let next = await sampler.sample(roots: [approved, project], disks: volumes, now: date)
        let row = try #require(next.rows.first { $0.relativePath.hasSuffix("workspaces/Repo/branch") })
        #expect(!next.pending && !next.partial)
        #expect(row.bytes >= 65536 && row.bytes < 524288)
        #expect(next.rows.reduce(Int64(0)) { $0 + $1.bytes } == row.bytes)
        let idle = await sampler.sample(roots: [approved], disks: volumes, now: date.addingTimeInterval(300))
        #expect(idle.rows.isEmpty && !idle.pending)
        let disconnected = await sampler.sample(roots: [approved], disks: [], now: date)
        #expect(disconnected.partial)
    }

    @Test @MainActor func cleanupHistoryRespectsTheMountedDiskAndRestart() throws {
        let suite = "Test.disk.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = DiskDiagnosisModel(directoryURL: dir, defaults: defaults, sampler: { [] })
        let disk = sample(22, now)
        model.ingest([disk], now: now)
        model.recordCleanup(at: now, url: URL(filePath: "/Volumes/Missing/cache"))
        #expect(model.cleanupDates.isEmpty)
        model.recordCleanup(at: now, url: dir)
        let restarted = DiskDiagnosisModel(directoryURL: dir, defaults: defaults, sampler: { [] })
        #expect(restarted.cleanupDates[disk.diskID] == now)
        #expect(GrowthWindow.cleanup.start(now: now, cleanup: now) == now)
    }
}

extension DiskPreventionTests {
    @Test @MainActor func capacityLoopPersistsFolderSamplesWithoutToolSelection() async throws {
        let suite = "Test.disk.loop.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appending(path: "approved", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data(repeating: 10, count: 4096).write(to: repo.appending(path: "sample"))
        CleanDevRootsStore(defaults: defaults).save([repo])
        let initial = sample(30, Date().addingTimeInterval(-300))
        let model = DiskDiagnosisModel(directoryURL: dir, defaults: defaults, sampler: { [initial] })
        model.start()
        try await waitUntil("first bounded sample") { !model.isRefreshing }
        model.stop()
        #expect(!model.growth.records.isEmpty)
        #expect(model.trend(for: initial.diskID)?.currentFreeBytes == 30 * gb)
        let resumed = DiskDiagnosisModel(directoryURL: dir, defaults: defaults, sampler: { [] })
        resumed.refreshNow()
        try await waitUntil("restore capacity history") { !resumed.isRefreshing }
        #expect(resumed.trend(for: initial.diskID)?.currentFreeBytes == 30 * gb)
        #expect(resumed.mounted.isEmpty)
        #expect(resumed.growth.records.count == model.growth.records.count)
    }
}
