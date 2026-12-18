import Foundation
import Testing

@testable import RadixCore

/// Regression tests: calling `skipDescendants()` after the enumerator returns a
/// symlink makes it skip the contents of the next directory it returns, so
/// every scanner that did so undercounted folders containing links.
@Suite
struct ScannerSymlinkTests {
    private static let fileSize = 4_096
    private static let fileCount = 200

    /// `root/target/` (empty), `root/link0…9` linking to it, and `root/dir0…9`
    /// each holding 20 regular files of 4096 bytes.
    /// The bug needs a link enumerated right before a `dirN` folder; interleaved names make
    /// APFS's name-hash order do that deterministically (the unfixed code counted 160 of 200).
    private func makeFixture(at root: URL, modifiedAt: Date? = nil) throws {
        let manager = FileManager.default
        let target = root.appendingPathComponent("target", isDirectory: true)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        for index in 0..<10 {
            try manager.createSymbolicLink(at: root.appendingPathComponent("link\(index)"), withDestinationURL: target)
            let directory = root.appendingPathComponent("dir\(index)", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            for fileIndex in 0..<20 {
                let file = directory.appendingPathComponent("file\(fileIndex).bin")
                // Distinct content per file so duplicate detection never groups them.
                var data = Data(repeating: 0, count: Self.fileSize)
                data[0] = UInt8(index)
                data[1] = UInt8(fileIndex)
                try data.write(to: file)
                if let modifiedAt {
                    try manager.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: file.path)
                }
            }
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test
    func userCacheItemCountsFilesAfterSymlinks() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try makeFixture(at: home.appendingPathComponent("Library/Caches/com.example.app"))

        let results = try await CleanScanner.scan(home: home).categories
        let item = try #require(results.first { $0.id == .userCaches }?.items.first)
        #expect(item.allocatedSize >= Int64(Self.fileCount * Self.fileSize))
    }

    @Test
    func oldDownloadsIncludeFilesAfterSymlinks() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        try makeFixture(at: home.appendingPathComponent("Downloads"), modifiedAt: now.addingTimeInterval(-365 * 24 * 60 * 60))

        let results = try await CleanScanner.scan(home: home, now: now).categories
        let oldDownloads = try #require(results.first { $0.id == .oldDownloads })
        #expect(oldDownloads.items.count == Self.fileCount)
    }

    @Test
    func largeOldItemsIncludeFilesAfterSymlinks() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try makeFixture(at: root, modifiedAt: now.addingTimeInterval(-365 * 24 * 60 * 60))

        let items = try CleanScanner.largeOldItems(
            in: [root], now: now, minSize: 0, maxAge: 24 * 60 * 60, exclusions: CleanScanExclusions([]), tick: {}
        )
        #expect(items.count == Self.fileCount)
    }

    @Test
    func directorySizeMeasurerCountsFilesAfterSymlinks() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFixture(at: root)

        let measurement = try DirectorySizeMeasurer.measure(root)
        #expect(measurement.fileCount == Self.fileCount)
    }

    @Test
    func largeFilesScannerFindsFilesAfterSymlinks() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFixture(at: root)

        let entries = try await LargeFilesScanner.scan(
            roots: [root], minimumSize: Int64(Self.fileSize), exclusions: CleanScanExclusions([])
        )
        #expect(entries.count == Self.fileCount)
    }
}
