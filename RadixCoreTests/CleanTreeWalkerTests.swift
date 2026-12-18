import Darwin
import Foundation
import Testing

@testable import RadixCore

@Suite
struct CleanTreeWalkerTests {
    /// What a walk saw: regular files by path with their allocated size, and the newest date.
    private struct Summary: Equatable {
        var sizes: [String: Int64] = [:]
        var newest: Date?

        var total: Int64 { sizes.values.reduce(0, +) }

        mutating func add(path: String, size: Int64, modifiedAt: Date?) {
            sizes[path] = size
            if let modifiedAt, modifiedAt > (newest ?? .distantPast) { newest = modifiedAt }
        }
    }

    private static let payload = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })

    /// The FileManager walk the Clean scanners used before the walker.
    private func reference(_ root: URL, skipsHiddenFiles: Bool = false, skipping skipped: String? = nil) -> Summary {
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey
        ]
        var summary = Summary()
        let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: skipsHiddenFiles ? [.skipsHiddenFiles] : [], errorHandler: { _, _ in true }
        )!
        while let url = enumerator.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
            if values.isDirectory == true, url.lastPathComponent == skipped {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true else { continue }
            summary.add(
                path: url.path,
                size: Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0),
                modifiedAt: values.contentModificationDate
            )
        }
        return summary
    }

    private func walk(
        _ root: URL, skipsHiddenFiles: Bool = false, skipping skipped: String? = nil, usesBulk: Bool = true
    ) throws -> Summary {
        var summary = Summary()
        try CleanTreeWalker.walk(
            root,
            skipsHiddenFiles: skipsHiddenFiles,
            shouldDescend: skipped.map { skipped in { _, name in name != skipped } },
            usesBulk: usesBulk
        ) { file in
            summary.add(path: file.path, size: file.allocatedSize, modifiedAt: file.modifiedAt)
        }
        return summary
    }

    private func write(_ url: URL, modifiedAt: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.payload.write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    private func check(_ result: Int32) throws {
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
    }

    /// Nested directories, hidden entries, symlinks, an empty directory, a package, a
    /// hard-link pair, a clone pair (when the volume clones), a resource fork and an
    /// unreadable directory.
    private func makeFixture() throws -> URL {
        // FileManager reports /private/var paths for /var temporary directories.
        let temporary = try makeTemporaryDirectory()
        let resolved = try #require(realpath(temporary.path, nil))
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let base = Date(timeIntervalSince1970: 1_700_000_000.25)
        try write(root.appending(path: "top.bin"), modifiedAt: base)
        try write(root.appending(path: "a/b/c/deep.bin"), modifiedAt: base.addingTimeInterval(500.5))
        try write(root.appending(path: "a/sibling.bin"))
        try write(root.appending(path: ".hidden.bin"))
        try write(root.appending(path: ".git/objects/pack.bin"))
        let flagged = root.appending(path: "a/flagged.bin")
        try write(flagged)
        try check(chflags(flagged.path, UInt32(UF_HIDDEN)))
        try FileManager.default.createDirectory(at: root.appending(path: "empty"), withIntermediateDirectories: true)
        try write(root.appending(path: "Tool.app/Contents/MacOS/Tool"))
        try write(root.appending(path: "Tool.app/Contents/Info.plist"))
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "dir-link"), withDestinationURL: root.appending(path: "a"))
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "a/file-link"), withDestinationURL: root.appending(path: "top.bin"))
        try write(root.appending(path: "after-links/z.bin"))
        try write(root.appending(path: "links/original.bin"))
        try check(link(root.appending(path: "links/original.bin").path, root.appending(path: "links/second.bin").path))
        if try TestFileSystem.supportsCloning() {
            try write(root.appending(path: "clones/source.bin"))
            try check(clonefile(
                root.appending(path: "clones/source.bin").path, root.appending(path: "clones/clone.bin").path, 0))
        }
        let forked = root.appending(path: "forked.bin")
        try write(forked)
        try setExtendedAttribute(named: XATTR_RESOURCEFORK_NAME, data: Self.payload + Self.payload, at: forked)
        let locked = root.appending(path: "locked")
        try write(locked.appending(path: "secret.bin"))
        try check(chmod(locked.path, 0))
        return root
    }

    private func remove(_ root: URL) {
        chmod(root.appending(path: "locked").path, 0o755)
        try? FileManager.default.removeItem(at: root)
    }

    @Test(arguments: [false, true])
    func matchesFileManager(usesBulk: Bool) throws {
        let root = try makeFixture()
        defer { remove(root) }

        let all = try walk(root, usesBulk: usesBulk)
        #expect(all == reference(root))
        #expect(all.sizes[root.appending(path: "Tool.app/Contents/MacOS/Tool").path] != nil)
        #expect(all.sizes[root.appending(path: ".git/objects/pack.bin").path] != nil)
        #expect(all.sizes.keys.allSatisfy { !$0.contains("link/") && !$0.hasSuffix("file-link") && !$0.contains("locked") })
        #expect(all.sizes.count == (try TestFileSystem.supportsCloning() ? 14 : 12))

        let visible = try walk(root, skipsHiddenFiles: true, usesBulk: usesBulk)
        #expect(visible == reference(root, skipsHiddenFiles: true))
        #expect(visible.sizes.count == all.sizes.count - 3)

        let pruned = try walk(root, skipping: "b", usesBulk: usesBulk)
        #expect(pruned == reference(root, skipping: "b"))
        #expect(pruned.sizes.count == all.sizes.count - 1)
    }

    @Test
    func resourceForkCountsTowardAllocatedSize() throws {
        let root = try makeFixture()
        defer { remove(root) }
        let forked = root.appending(path: "forked.bin").path
        let plain = root.appending(path: "top.bin").path
        let sizes = try walk(root).sizes
        #expect(try #require(sizes[forked]) > (try #require(sizes[plain])))
    }

    @Test
    func symlinkRootIsNotFollowed() throws {
        let root = try makeFixture()
        defer { remove(root) }
        let link = root.appending(path: "dir-link")
        #expect(try walk(link) == Summary())
        #expect(reference(link) == Summary())
    }

    @Test
    func reclaimMatchesPerFileProbe() throws {
        let root = try makeFixture()
        defer { remove(root) }
        if try TestFileSystem.supportsCloning() {
            // A clone that diverged shares only some blocks: the PRIVATESIZE path.
            let diverged = root.appending(path: "clones/diverged.bin")
            try check(clonefile(root.appending(path: "clones/source.bin").path, diverged.path, 0))
            let handle = try FileHandle(forWritingTo: diverged)
            try handle.write(contentsOf: Data(repeating: 0xFF, count: 4096))
            try handle.close()
        }
        for item in ["links", "clones", "a", ""] {
            let url = item.isEmpty ? root : root.appending(path: item)
            var expected = ReclaimTally()
            var actual = ReclaimTally()
            var fallback = ReclaimTally()
            for (path, size) in reference(url).sizes {
                expected.addFile(at: URL(fileURLWithPath: path), allocatedSize: size)
            }
            try CleanTreeWalker.walk(url) { actual.addFile($0) }
            try CleanTreeWalker.walk(url, usesBulk: false) { fallback.addFile($0) }
            #expect(actual.finish() == expected.finish(), "\(item)")
            #expect(fallback.finish() == expected.finish(), "\(item)")
        }
    }

    @Test
    func tickRunsPerEntryAndStopsTheWalk() throws {
        let root = try makeFixture()
        defer { remove(root) }
        struct Stop: Error {}
        var ticks = 0
        try CleanTreeWalker.walk(root, tick: { ticks += 1 }) { _ in }
        #expect(ticks > reference(root).sizes.count)

        var visited = 0
        #expect(throws: Stop.self) {
            try CleanTreeWalker.walk(root, tick: { throw Stop() }) { _ in visited += 1 }
        }
        #expect(visited == 0)
    }
}
