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

    @Test func unavailableProbeNeverPromisesAllocatedBytes() throws {
        try #require(try TestFileSystem.supportsCloning())
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try makeItem("a", in: root)
        let source = try writeFile(root.appendingPathComponent("outside"))
        let copy = item.appendingPathComponent("clone")
        try clone(source, to: copy)

        let index = try index([item], probe: { _ in nil })
        #expect(index.reclaimableBytes(for: [item]) == 0)
        #expect(index.isPartial(for: [item]))
        #expect(index.isPartial(for: [root]))
        #expect(!index.isPartial(for: []))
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
        #expect(reclaim.exclusiveBytes == 40 + 100 + 10)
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

    // MARK: Clean scan and model

    @Test @MainActor func scanEstimatesOneCopyForACacheHoldingAFileAndItsClone() async throws {
        try #require(try TestFileSystem.supportsCloning())
        let home = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent("Library/Caches/com.example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let file = try writeFile(cache.appendingPathComponent("data"), bytes: 512 * 1024)
        try clone(file, to: cache.appendingPathComponent("copy"))

        let scan = try await CleanScanner.scan(home: home)
        let item = try #require(scan.categories.first { $0.id == .userCaches }?.items.first)
        expectClose(item.allocatedSize, 2 * (try allocatedSize(file)))
        let model = CleanModel(codeSignCloneRoot: nil)
        model.apply(scan)
        expectClose(scan.reclaim.reclaimableBytes(for: [item.url]), try allocatedSize(file))
        #expect(model.estimatedSize(for: .userCaches) == 0)
        #expect(model.freedSize(for: model.categories.flatMap(\.items)) == 0)
    }

    @Test func clonesOfAnInstalledBrowserFreeNothingUntilItIsGone() throws {
        try #require(try TestFileSystem.supportsCloning())
        let base = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try makeItem("X", in: base)
        let installed = try writeFile(base.appendingPathComponent("Google Chrome"))
        var clones: [URL] = []
        for name in ["code_sign_clone.Aaaaaa", "code_sign_clone.Bbbbbb"] {
            let clone = root.appendingPathComponent("com.google.Chrome.code_sign_clone/\(name)")
            let binary = clone.appendingPathComponent("Google Chrome.app/Contents/MacOS/Google Chrome")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try self.clone(installed, to: binary)
            clones.append(clone)
        }
        let processes = [SystemProcessInfo(pid: 9, name: "launchd", executablePath: "/sbin/launchd")]
        func estimate() -> Int64 {
            var reclaims: [URL: ItemReclaim] = [:]
            let category = CleanScanner.codeSignCloneCategory(root: root, processes: processes, now: Date(), verifiedCopy: { _, _ in true }) {
                reclaims[$0] = $1
            }
            #expect(Set(category.items.map(\.url)) == Set(reclaims.keys))
            return CleanReclaimIndex(reclaims).reclaimableBytes(for: category.items.map(\.url))
        }
        let copy = try allocatedSize(installed)

        expectClose(estimate(), 0)
        try FileManager.default.removeItem(at: installed)
        expectClose(estimate(), copy)
    }

    @Test @MainActor func modelFreedSizesUseTheIndex() throws {
        let family = ItemReclaim.Family(bytes: 1_000, membersInside: 1, totalMembers: 2)
        let key = SharedStorageKey.clone(device: 1, cloneID: 7)
        let base = URL(fileURLWithPath: "/tmp/radix-model", isDirectory: true)
        func url(_ name: String) -> URL { base.appendingPathComponent(name) }
        func item(_ name: String, _ category: CleanCategoryID, block: CodeSignCloneBlock? = nil) -> CleanItem {
            CleanItem(url: url(name), name: name, allocatedSize: 1_100, modifiedAt: nil, category: category, codeSignBlock: block)
        }
        let shared = ItemReclaim(exclusiveBytes: 100, families: [key: family])
        // Independent two-member families; three members claiming a total
        // of two must instead be treated as inconsistent scan evidence.
        let browser = ItemReclaim(exclusiveBytes: 100, families: [.clone(device: 1, cloneID: 8): family])
        let index = CleanReclaimIndex([
            url("a"): shared, url("b"): shared,
            url("free"): browser, url("busy"): browser,
            url("vm"): ItemReclaim(exclusiveBytes: 5_000),
        ])
        let model = CleanModel(codeSignCloneRoot: nil)
        model.apply(CleanScanResult(categories: [
            CleanCategoryResult(id: .oldDownloads, items: [item("a", .oldDownloads), item("b", .oldDownloads)]),
            CleanCategoryResult(id: .browserCodeSignClones, items: [
                item("free", .browserCodeSignClones), item("busy", .browserCodeSignClones, block: .inUse),
            ]),
            CleanCategoryResult(id: .dockerData, items: [item("vm", .dockerData)]),
        ], runningBuildTools: [], reclaim: index))

        #expect(model.shownSize(of: model.selectedItems) == 0)
        model.selectedIDs = [url("a")]
        #expect(model.shownSize(of: model.selectedItems) == 100)
        model.selectedIDs = [url("a"), url("b")]
        #expect(model.shownSize(of: model.selectedItems) == 1_200)
        #expect(model.shownSize(of: model.removableClones) == 100)
        #expect(model.estimatedSize(for: .browserCodeSignClones) == 100)
        #expect(model.estimatedSize(for: .dockerData) == nil)
        let items = model.categories.flatMap(\.items)
        #expect(model.estimatedSize(for: try #require(items.first { $0.category == .dockerData })) == nil)
        #expect(model.estimatedSize(for: try #require(items.first { $0.url == url("free") })) == 100)
        #expect(model.freedSize(for: model.categories.flatMap(\.items)) == 1_300)
        // Docker data is excluded; the busy clone is not cleanable.
        #expect(model.freedSize(for: items.filter { $0.codeSignBlock == nil }) == 1_300)

        // What Clean shows is what deleting frees, never the listed size.
        let categories = Dictionary(uniqueKeysWithValues: model.categories.map { ($0.id, $0) })
        #expect(model.shownSize(of: [try #require(items.first { $0.url == url("free") })]) == 100)
        #expect(model.shownSize(for: try #require(categories[.browserCodeSignClones])) == 100)
        // Docker data has no estimate, so its listed size stays.
        #expect(model.shownSize(for: try #require(categories[.dockerData])) == 1_100)
        // A risk group counts storage shared across its categories once.
        for risk in CleanRisk.allCases {
            let riskItems = model.items(for: risk).flatMap(\.items)
            #expect(model.shownSize(for: risk) == (riskItems.isEmpty ? nil : model.shownSize(of: riskItems)))
        }

        model.removeItems([url("b")])
        #expect(model.estimatedSize(for: .oldDownloads) == 100)
        #expect(model.shownSize(for: try #require(model.categories.first)) == 100)
    }
}

extension CleanReclaimEstimateTests {
    @Test func aliasesAndNestedSelectionCannotCompleteAnOutsideCloneFamily() {
        let root = URL(filePath: "/Users/fixture/Cache")
        let nested = root.appending(path: "files")
        let alias = URL(filePath: "/System/Volumes/Data/Users/fixture/Cache")
        let sibling = URL(filePath: "/Users/fixture/Cache-old")
        let family = ItemReclaim.Family(bytes: 64, membersInside: 1, totalMembers: 2)
        let clone = SharedStorageKey.clone(device: 7, cloneID: 2)
        let item = ItemReclaim(exclusiveBytes: 30, families: [clone: family])
        let index = CleanReclaimIndex([
            root: item, alias: item, nested: ItemReclaim(exclusiveBytes: 20, families: [clone: family]),
            sibling: ItemReclaim(exclusiveBytes: 40)
        ])
        #expect(index.reclaimableBytes(for: [nested]) == 20)
        #expect(index.reclaimableBytes(for: [nested, root, alias, sibling]) == 70)
        #expect(index.reclaimableBytes(for: [alias, root, nested]) == 30)
    }

    @Test func missingPrivateBlocksAndOutsideClonedHardLinkAreExcluded() {
        var tally = ReclaimTally()
        tally.addFile(allocatedSize: 8_192, attributes: FileStorageAttributes(
            device: 1, inode: 9, linkCount: 1, privateSize: nil, cloneID: 101,
            cloneReferenceCount: 2, extendedFlags: UInt64(EF_MAY_SHARE_BLOCKS)))
        for _ in 0..<2 {
            tally.addFile(allocatedSize: 4_096, attributes: FileStorageAttributes(
                device: 1, inode: 10, linkCount: 2, privateSize: nil, cloneID: 102,
                cloneReferenceCount: 2, extendedFlags: FileStorageAttributes.sharesAllBlocks))
        }
        #expect(tally.finish().exclusiveBytes == 0)
        #expect(tally.finish().isPartial)
    }

    @Test func clonedInodeRequiresBothLinksAndTheOtherClone() {
        let urls = ["original", "link", "copy"].map { URL(filePath: "/fixture/" + $0) }
        var indexItems: [URL: ItemReclaim] = [:]
        for (offset, url) in urls.enumerated() {
            var tally = ReclaimTally()
            tally.addFile(allocatedSize: 4_096, attributes: FileStorageAttributes(
                device: 1, inode: offset == 2 ? 11 : 10, linkCount: offset == 2 ? 1 : 2,
                privateSize: nil, cloneID: 102, cloneReferenceCount: 2,
                extendedFlags: FileStorageAttributes.sharesAllBlocks))
            indexItems[url] = tally.finish()
        }
        let index = CleanReclaimIndex(indexItems)
        #expect(index.reclaimableBytes(for: urls.prefix(2)) == 0)
        #expect(index.reclaimableBytes(for: urls.dropFirst()) == 0)
        #expect(index.reclaimableBytes(for: urls) == 4_096)
        #expect(!index.isPartial(for: urls))
    }

    @Test func inconsistentCloneCountsDoNotPromiseSharedSpace() {
        let clone = SharedStorageKey.clone(device: 1, cloneID: 88)
        let item = ItemReclaim(exclusiveBytes: 128, families: [
            clone: .init(bytes: 32_768, membersInside: 1, totalMembers: 2)
        ])
        let urls = ["one", "two", "three"].map { URL(filePath: "/fixture/" + $0) }
        let index = CleanReclaimIndex(Dictionary(uniqueKeysWithValues: urls.map { ($0, item) }))
        #expect(index.reclaimableBytes(for: urls) == 384)
        #expect(index.isPartial(for: urls))
    }

    @Test func sparseFileDoesNotPromiseLogicalLength() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile(root.appending(path: "sparse"), bytes: 16)
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 64 * 1_024 * 1_024)
        try writer.close()
        let allocated = try allocatedSize(file)
        try #require(allocated < 64 * 1_024 * 1_024)
        #expect(try index([root]).reclaimableBytes(for: [root]) <= allocated)
    }
}
