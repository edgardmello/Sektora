import Darwin
import Foundation
import Testing

@testable import RadixCore

@Suite
struct CleanReclaimEstimateTests {
    private static let size = 1024 * 1024
    /// Block rounding and metadata slack allowed when comparing byte totals.
    private static let tolerance: Int64 = 64 * 1024

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-reclaim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeItem(_ name: String, in root: URL) throws -> URL {
        let item = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        return item
    }

    @discardableResult
    private func writeFile(_ url: URL, bytes: Int = size) throws -> URL {
        try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: url)
        return url
    }

    private func clone(_ source: URL, to destination: URL) throws {
        guard clonefile(source.path, destination.path, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno)!)
        }
    }

    private func hardLink(_ source: URL, to destination: URL) throws {
        guard link(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno)!)
        }
    }

    private func allocatedSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }

    /// Walks an item like the Clean scanners do: regular files only, with their allocated size.
    private func reclaim(
        of item: URL,
        probe: @escaping ReclaimTally.Probe = FileStorageAttributes.read
    ) throws -> ItemReclaim {
        var tally = ReclaimTally(probe: probe)
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        let enumerator = try #require(FileManager.default.enumerator(at: item, includingPropertiesForKeys: keys))
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }
            tally.addFile(at: url, allocatedSize: Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0))
        }
        return tally.finish()
    }

    private func index(_ items: [URL], probe: @escaping ReclaimTally.Probe = FileStorageAttributes.read) throws
        -> CleanReclaimIndex
    {
        try CleanReclaimIndex(Dictionary(uniqueKeysWithValues: items.map { ($0, try reclaim(of: $0, probe: probe)) }))
    }

    private func expectClose(_ actual: Int64, _ expected: Int64, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(actual - expected) <= Self.tolerance, "\(actual) vs \(expected)", sourceLocation: sourceLocation)
    }

    @Test func uniqueFileReclaimsItsAllocatedSize() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeItem("a", in: root)
        let file = try writeFile(item.appendingPathComponent("file"))

        let index = try index([item])
        expectClose(index.reclaimableBytes(for: [item]), try allocatedSize(file))
    }

    @Test func fileAndCloneInsideOneItemCountOnce() throws {
        try #require(try TestFileSystem.supportsCloning())
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeItem("a", in: root)
        let file = try writeFile(item.appendingPathComponent("file"))
        try clone(file, to: item.appendingPathComponent("clone"))

        let reclaim = try reclaim(of: item)
        #expect(reclaim.families.isEmpty)
        expectClose(reclaim.exclusiveBytes, try allocatedSize(file))
    }

    @Test func cloneSplitAcrossItemsFreesOnlyTogether() throws {
        try #require(try TestFileSystem.supportsCloning())
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeItem("a", in: root)
        let b = try makeItem("b", in: root)
        let file = try writeFile(a.appendingPathComponent("file"))
        try clone(file, to: b.appendingPathComponent("clone"))

        let index = try index([a, b])
        expectClose(index.reclaimableBytes(for: [a]), 0)
        expectClose(index.reclaimableBytes(for: [b]), 0)
        expectClose(index.reclaimableBytes(for: [a, b]), try allocatedSize(file))
    }

    @Test func cloneOfOutsideSourceFreesNothingAndIsPruned() throws {
        try #require(try TestFileSystem.supportsCloning())
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeItem("a", in: root)
        let source = try writeFile(root.appendingPathComponent("outside"))
        try clone(source, to: item.appendingPathComponent("clone"))

        let reclaim = try reclaim(of: item)
        #expect(reclaim.families.count == 1)
        let index = CleanReclaimIndex([item: reclaim])
        expectClose(index.reclaimableBytes(for: [item]), 0)
        #expect(index.items[item]?.families.isEmpty == true)
    }

    @Test func hardLinksSplitAcrossItemsFreeOnlyTogether() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeItem("a", in: root)
        let b = try makeItem("b", in: root)
        let file = try writeFile(a.appendingPathComponent("file"))
        try hardLink(file, to: b.appendingPathComponent("link"))

        let index = try index([a, b])
        #expect(index.reclaimableBytes(for: [a]) == 0)
        #expect(index.reclaimableBytes(for: [b]) == 0)
        #expect(index.reclaimableBytes(for: [a, b]) == (try allocatedSize(file)))
    }

    @Test func partlyOverwrittenCloneCountsItsPrivateBytes() throws {
        try #require(try TestFileSystem.supportsCloning())
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeItem("a", in: root)
        let source = try writeFile(root.appendingPathComponent("outside"))
        let copy = item.appendingPathComponent("clone")
        try clone(source, to: copy)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.write(contentsOf: Data(repeating: 0xEE, count: 64 * 1024))
        try handle.close()

        let index = try index([item])
        let freed = index.reclaimableBytes(for: [item])
        #expect(freed > 0)
        #expect(freed < (try allocatedSize(copy)) / 2)
    }

    @Test func unavailableProbeFallsBackToAllocatedSize() throws {
        try #require(try TestFileSystem.supportsCloning())
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeItem("a", in: root)
        let source = try writeFile(root.appendingPathComponent("outside"))
        let copy = item.appendingPathComponent("clone")
        try clone(source, to: copy)

        let index = try index([item], probe: { _ in nil })
        #expect(index.reclaimableBytes(for: [item]) == (try allocatedSize(copy)))
    }

    @Test func walkerSuppliedAttributesAreClassified() {
        func attributes(inode: UInt64, private: Int64?, cloneID: UInt64 = 0, refs: UInt32 = 0, flags: UInt64 = 0)
            -> FileStorageAttributes
        {
            FileStorageAttributes(
                device: 1, inode: inode, linkCount: 1, privateSize: `private`,
                cloneID: cloneID, cloneReferenceCount: refs, extendedFlags: flags)
        }
        let shared = FileStorageAttributes.sharesAllBlocks
        var tally = ReclaimTally(probe: { _ in nil })
        tally.addFile(allocatedSize: 100, attributes: attributes(inode: 1, private: 40))
        tally.addFile(allocatedSize: 100, attributes: attributes(inode: 2, private: nil))
        // Refcount 2 but shared blocks not flagged: private bytes only.
        tally.addFile(allocatedSize: 100, attributes: attributes(inode: 3, private: 10, cloneID: 7, refs: 2))
        tally.addFile(allocatedSize: 100, attributes: attributes(inode: 4, private: 0, cloneID: 9, refs: 3, flags: shared))
        tally.addFile(allocatedSize: 100, attributes: attributes(inode: 5, private: 0, cloneID: 9, refs: 3, flags: shared))
        tally.addFile(allocatedSize: 100, attributes: nil)

        let reclaim = tally.finish()
        #expect(reclaim.exclusiveBytes == 40 + 100 + 10 + 100)
        #expect(reclaim.families == [.clone(device: 1, cloneID: 9): .init(bytes: 100, membersInside: 2, totalMembers: 3)])
    }

    @Test func meaningfullyLowerBoundaries() {
        #expect(CleanReclaimIndex.isMeaningfullyLower(freed: 89, listed: 100))
        #expect(!CleanReclaimIndex.isMeaningfullyLower(freed: 90, listed: 100))
        #expect(!CleanReclaimIndex.isMeaningfullyLower(freed: 100, listed: 100))
        #expect(!CleanReclaimIndex.isMeaningfullyLower(freed: 0, listed: 0))
    }

    @Test func duplicateURLsAreCountedOnce() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeItem("a", in: root)
        let b = try makeItem("b", in: root)
        let file = try writeFile(a.appendingPathComponent("file"))
        try hardLink(file, to: b.appendingPathComponent("link"))
        let unique = try writeFile(a.appendingPathComponent("unique"))
        let expected = try allocatedSize(file) + allocatedSize(unique)

        let index = try index([a, b])
        #expect(index.reclaimableBytes(for: [a, a, b, b]) == expected)
        #expect(index.reclaimableBytes(for: [a, a]) == (try allocatedSize(unique)))
        #expect(CleanReclaimIndex.empty.reclaimableBytes(for: [a]) == 0)
    }
}
