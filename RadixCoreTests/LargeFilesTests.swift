import Foundation
import Testing

@testable import RadixCore

@Suite
struct LargeFilesScannerTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-large-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(count: bytes).write(to: url)
    }

    @Test
    func findsFilesAboveThresholdSortedBySize() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(3_000_000, to: root.appendingPathComponent("big.bin"))
        try write(1_500_000, to: root.appendingPathComponent("medium.bin"))
        try write(10_000, to: root.appendingPathComponent("small.bin"))

        let entries = try await LargeFilesScanner.scan(roots: [root], minimumSize: 1_000_000)

        #expect(entries.map(\.name) == ["big.bin", "medium.bin"])
        #expect(entries[0].allocatedSize >= 3_000_000)
        #expect(entries[0].allocatedSize >= entries[1].allocatedSize)
    }

    @Test
    func traversesSubdirectoriesAndPackages() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(2_000_000, to: root.appendingPathComponent("nested/deep/image.img"))
        try write(2_000_000, to: root.appendingPathComponent("bundle.bundle/Contents/disk.img"))

        let entries = try await LargeFilesScanner.scan(roots: [root], minimumSize: 1_000_000)

        #expect(entries.count == 2)
        #expect(entries.contains { $0.url.lastPathComponent == "image.img" })
        #expect(entries.contains { $0.url.lastPathComponent == "disk.img" })
    }

    @Test
    func skipsHiddenFiles() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(2_000_000, to: root.appendingPathComponent(".hidden/huge.bin"))
        try write(2_000_000, to: root.appendingPathComponent("visible.bin"))

        let entries = try await LargeFilesScanner.scan(roots: [root], minimumSize: 1_000_000)

        #expect(entries.map(\.name) == ["visible.bin"])
    }

    @Test
    func doesNotFollowSymlinks() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("real.bin")
        try write(2_000_000, to: target)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.bin"),
            withDestinationURL: target
        )

        let entries = try await LargeFilesScanner.scan(roots: [root], minimumSize: 1_000_000)

        #expect(entries.map(\.name) == ["real.bin"])
    }

    @Test
    func deduplicatesOverlappingRoots() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(2_000_000, to: root.appendingPathComponent("only.bin"))

        let entries = try await LargeFilesScanner.scan(
            roots: [root, root],
            minimumSize: 1_000_000
        )

        #expect(entries.count == 1)
    }

    @Test
    func reportsProgress() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(2_000_000, to: root.appendingPathComponent("a.bin"))

        let counter = ProgressCounter()
        _ = try await LargeFilesScanner.scan(roots: [root], minimumSize: 1_000_000) { count in
            counter.record(count)
        }

        #expect(counter.lastValue > 0)
    }
}

private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var lastValue: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func record(_ count: Int) {
        lock.lock()
        value = count
        lock.unlock()
    }
}
extension LargeFilesScannerTests {
    @Test func overlappingRootsVisitEachEntryOnce() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appending(path: "nested")
        try write(8_192, to: nested.appending(path: "data"))
        let count = ProgressCounter()
        let entries = try await LargeFilesScanner.scan(roots: [nested, root, root], minimumSize: 1) { count.record($0) }
        #expect(entries.count == 1)
        #expect(count.lastValue == 2)
    }
}

extension LargeFilesScannerTests {
    @Test @MainActor func selectedHardLinksShareAllocationAndProtectedFilesAreUnavailable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "sample-a")
        let second = root.appending(path: "sample-b")
        let modelFile = root.appending(path: "local-catalog/snapshot")
        try write(8_192, to: first)
        try FileManager.default.linkItem(at: first, to: second)
        try write(8_192, to: modelFile)
        let policy = TrashSafetyPolicy(homeDirectory: root, mountedVolumeURLs: [],
                                       protectedLocations: [modelFile.deletingLastPathComponent()])
        var result = try await LargeFilesScanner.inventory(roots: [root], minimumSize: 1, policy: policy)
        #expect(result.entries.count == 3)
        #expect(!result.isIncomplete)
        #expect(result.entries.first { $0.url == modelFile }?.preview == nil)
        let expected = try #require(result.entries.first { $0.url == first }?.allocatedSize)
        // Display tiny fixtures at two slider stops without allocating hundreds of MiB.
        for i in result.entries.indices {
            let entry = result.entries[i]
            let stop = entry.url == second ? 1 : 2
            var display = LargeFileEntry(url: entry.url, name: entry.name,
                                         allocatedSize: LargeFilesModel.thresholdSteps[stop], modifiedAt: nil)
            display.preview = entry.preview
            result.entries[i] = display
        }
        let model = LargeFilesModel()
        model.apply(result)
        model.thresholdIndex = 1
        model.toggleSelection(modelFile)
        #expect(model.selectedEntries.isEmpty)
        model.toggleSelection(first)
        #expect(model.selectedRecovery.bytes == 0)
        model.toggleSelection(second)
        #expect(model.selectedRecovery.bytes == expected)
        #expect(!model.selectedRecovery.isPartial)
        model.thresholdIndex = 2
        #expect(model.selectedRecovery.bytes == 0)
        model.cancelScan()
        #expect(model.selectedEntries.isEmpty)
    }

    @Test func disconnectedInventoryDoesNotPromiseSpace() async throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let result = try await LargeFilesScanner.inventory(roots: [missing], minimumSize: 1)
        #expect(result.isIncomplete)
        #expect(result.entries.isEmpty)
    }
}
