import Foundation
import Testing
@testable import RadixCore

@Suite("Isolated developer artifacts")
struct SelectiveArtifactTests {
    private let idle = [SystemProcessInfo(pid: 1, name: "Finder", executablePath: "/System/Finder")]

    private func put(_ path: String, _ text: String, in root: URL) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func git(_ args: [String], in root: URL) throws {
        let task = Process()
        task.environment = ["GIT_CONFIG_NOSYSTEM": "1", "HOME": root.path]
        task.executableURL = URL(filePath: "/usr/bin/git")
        task.arguments = ["-C", root.path, "-c", "user.name=Test", "-c", "user.email=test@example.test"] + args
        try task.run()
        task.waitUntilExit()
        try #require(task.terminationStatus == 0)
    }

    private func commit(_ root: URL) throws {
        try put(".gitignore", ".build/\nnode_modules/\n", in: root)
        try git(["init", "-q"], in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-qm", "fixture"], in: root)
    }

    @Test func swiftSlicesPreserveSourcesProductsAndNestedRepos() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Package.swift", "// swift-tools-version: 6.2\nimport PackageDescription", in: root)
        try commit(root)
        let cache = root.appending(path: ".build/xcode-derived-data")
        let cas = cache.appending(path: "CompilationCache.noindex/generic/v1.1/index.v1")
        try FileManager.default.createDirectory(at: cas.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x53, 0xba, 0x7a, 0xda, 1, 0, 0, 0, 7]).write(to: cas)
        let object = cache.appending(path: "Build/Intermediates.noindex/Lib.build/Objects-normal/arm64/Lib.o")
        try FileManager.default.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
        var binary = Data([0xcf, 0xfa, 0xed, 0xfe] + [UInt8](repeating: 0, count: 28))
        binary[12] = 1
        try binary.write(to: object)
        for (path, contents) in [
            "xcode-derived-data/ModuleCache.noindex/ABC/Foo-HASH.pcm": "CPCH\u{1}\u{8}\0\0fixture",
            "xcode-derived-data/SDKStatCaches.noindex/macosx-xyz.sdkstatcache": "STATfixture",
            "xcode-derived-data/Index.noindex/DataStore/v5/units/Lib-ABC": "IDXU\u{1}\u{8}\0\0fixture",
            "index-build/arm64-apple-macosx/debug/index/store/v5/records/33/Lib.swift-123": "IDXR\u{1}\u{8}\0\0fixture",
            "arm64-apple-macosx/debug/ModuleCache/Lib-ABC.pcm": "CPCH\u{1}\u{8}\0\0fixture",
            "checkouts/Local/.git/HEAD": "unique",
            "repositories/Local/data": "unique",
            "xcode-derived-data/SourcePackages/a": "unique",
            "xcode-derived-data/Build/Products/Release/Demo.app/Contents/Info.plist": "unique"
        ] {
            try put(".build/" + path, contents, in: root)
        }
        let result = try await BuildArtifactScanner.scan(roots: [root, root.appending(path: ".build")], processes: idle)
        #expect(Set(result.output.map(\.name)) == [
            "ModuleCache.noindex", "SDKStatCaches.noindex", "CompilationCache.noindex",
            "Index.noindex", "Objects-normal", "store", "ModuleCache"
        ])
        #expect(result.reclaims.count == 7)
        #expect(result.output.allSatisfy { $0.canBulkSelect && $0.preview != nil })
        let module = try #require(result.output.first { $0.name == "ModuleCache" })
        #expect(BuildArtifactScanner.canMoveNow(module, processes: idle))
        #expect(!BuildArtifactScanner.canMoveNow(module, processes: [
            SystemProcessInfo(pid: 2, name: "swift-frontend", executablePath: "/bin/swift-frontend")
        ]))
        try put(".build/arm64-apple-macosx/debug/ModuleCache/unique.swift", "original", in: root)
        #expect(!BuildArtifactScanner.canMoveNow(module, processes: idle))
        let changed = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(!changed.output.contains { $0.url == module.url })
        #expect(changed.trackedOutput.contains { $0.url == module.url && $0.artifactBlock == .unverifiedContents })
    }

    @Test func fakeCacheNamesAreNeverProof() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Package.swift", "// swift-tools-version: 6.2\nimport PackageDescription", in: root)
        try commit(root)
        for file in ["ModuleCache.noindex/Notes.pcm", "SDKStatCaches.noindex/Demo.sdkstatcache",
                     "CompilationCache.noindex/data.cas", "Build/Intermediates.noindex/Demo.build/Objects-normal/item.o"] {
            try put(".build/xcode-derived-data/" + file, "my only original copy", in: root)
        }
        let scan = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(scan.output.isEmpty)
        #expect(scan.trackedOutput.count == 4)
        #expect(scan.reclaims.isEmpty)
    }

    @Test func localNpmCopiesRequireFullContentEquivalence() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dependency = #"{"version":"1.0.0","resolved":"file:packages/lib"}"#
        let manifest = #"{"name":"demo","version":"1.0.0","packageManager":"npm@11.0.0","dependencies":{"lib":"file:packages/lib"}}"#
        let package = #"{"name":"lib","version":"1.0.0"}"#
        try put("package.json", manifest, in: root)
        try put("package-lock.json", """
        {"lockfileVersion":3,"packages":{"":\(manifest),"node_modules/lib":\(dependency)}}
        """, in: root)
        try put("packages/lib/package.json", package, in: root)
        try put("packages/lib/index.js", "export default 1", in: root)
        try commit(root)
        try put("node_modules/.package-lock.json", """
        {"lockfileVersion":3,"packages":{"node_modules/lib":\(dependency)}}
        """, in: root)
        try put("node_modules/lib/package.json", package, in: root)
        try put("node_modules/lib/index.js", "export default 1", in: root)
        let result = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        let item = try #require(result.dependencies.first)
        #expect(!item.canBulkSelect)
        #expect(item.canTrash)
        #expect(BuildArtifactScanner.canMoveNow(item, processes: idle))
        try put("node_modules/lib/index.js", "export default 2", in: root)
        #expect(!BuildArtifactScanner.canMoveNow(item, processes: idle))
        let modified = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(modified.dependencies.isEmpty)
        #expect(modified.reclaims.isEmpty)
    }

    @Test func largeTreeWithOverlappingRootsIsMeasuredOnce() async throws {
        let parent = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let repo = parent.appending(path: "example")
        try put("Package.swift", "// swift-tools-version: 6.2\nimport PackageDescription", in: repo)
        try commit(repo)
        let cache = ".build/arm64-apple-macosx/debug/ModuleCache"
        for i in 0..<3000 { try put(cache + "/File-\(i).pcm", "CPCH\u{1}\u{8}\0\0fixture", in: repo) }
        let start = ContinuousClock.now
        let scan = try await BuildArtifactScanner.scan(roots: [parent, repo], processes: idle)
        let elapsed = start.duration(to: .now)
        print("Artifact scan (3,000 files, overlapping roots) \(elapsed)")
        #expect(scan.output.count == 1)
        #expect(scan.reclaims.count == 1)
    }
}

extension SelectiveArtifactTests {
    @Test func repositoriesInsideDownloadsAndMountedRootsStayProtected() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let repo = home.appending(path: "Downloads/TestVolume/work", directoryHint: .isDirectory)
        try put("original.txt", String(repeating: "A", count: 8192), in: repo)
        try commit(repo)
        let file = repo.appending(path: "original.txt")
        let alias = home.appending(path: "alternate")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repo)
        let volume = repo.deletingLastPathComponent()
        let policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [volume])
        #expect(policy.blocksSystemRoot(at: volume))
        #expect(policy.blocksPermanentDeletion(at: volume, isDirectory: true))
        #expect(BuildArtifactScanner.hasRepositoryAncestor(alias.appending(path: "original.txt")))
        #expect(CleanupPreview.capture(alias.appending(path: "original.txt")) == nil)

        let result = try await CleanScanner.scan(home: home, now: Date().addingTimeInterval(120 * 86400),
                                                 devRoots: [volume, alias], processes: idle)
        let old = result.categories.flatMap(\.items).filter { $0.name == "original.txt" }
        #expect(!old.isEmpty)
        #expect(old.allSatisfy { !$0.canTrash && !$0.canBulkSelect })
        var forged = CleanItem(url: file, name: "original.txt", allocatedSize: 8192, modifiedAt: nil, category: .oldDownloads)
        forged.preview = CleanupPreview.capture(file)
        try #require(forged.preview != nil)
        let executor = ToolTrashExecutor(
            home: home, processes: { [idle] in idle }, isIdle: { _ in true },
            move: { _ in Issue.record("Git file in Downloads reached the move operation") }
        )
        let report = await executor.execute([.clean(forged)], isReadOnly: { false })
        #expect(report.moved.isEmpty)
        #expect(report.blocked == [file])
    }
}

extension SelectiveArtifactTests {
    @Test func worktreeRequiresAnIntactBacklinkAndNoLinksInCache() async throws {
        let parent = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let repo = parent.appending(path: "primary", directoryHint: .isDirectory)
        let linked = parent.appending(path: "orca/workspaces/mock/linked", directoryHint: .isDirectory)
        try put("Package.swift", "// swift-tools-version: 6.2\nimport PackageDescription", in: repo)
        try commit(repo)
        try git(["worktree", "add", "-q", "--detach", linked.path, "HEAD"], in: repo)
        try put(".build/xcode-derived-data/SDKStatCaches.noindex/macosx27.3-TEST.sdkstatcache", "STATfixture", in: linked)
        let ready = try await BuildArtifactScanner.scan(roots: [linked], processes: idle)
        let item = try #require(ready.output.first)
        #expect(BuildArtifactScanner.canMoveNow(item, processes: idle))

        let link = item.url.appending(path: "other.sdkstatcache")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo.appending(path: "Package.swift"))
        #expect(!BuildArtifactScanner.canMoveNow(item, processes: idle))
        let mixed = try await BuildArtifactScanner.scan(roots: [linked], processes: idle)
        #expect(mixed.output.isEmpty)
        try FileManager.default.removeItem(at: link)
        try put(".git/worktrees/linked/gitdir", "missing/.git", in: repo)
        #expect(!BuildArtifactScanner.canMoveNow(item, processes: idle))
        let broken = try await BuildArtifactScanner.scan(roots: [linked], processes: idle)
        #expect(broken.trackedOutput.first?.artifactBlock == .unknown)
        #expect(broken.reclaims.isEmpty)
    }
}
