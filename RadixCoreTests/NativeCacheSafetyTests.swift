import Darwin
import Foundation
import os
import Testing
@testable import RadixCore

@Suite("Native cache authorization")
struct NativeCacheSafetyTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("native-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func item(_ url: URL, command: CacheCleanup = .uv) -> CleanItem {
        CleanItem(url: url, name: "uv", allocatedSize: 1024, modifiedAt: nil,
                  category: .packageCaches, cleanupCommand: command)
    }

    @Test func staleOrFabricatedItemsCannotStartACommand() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let executor = CacheCleanupExecutor(resolve: { _ in URL(filePath: "/fixture/uv") },
            run: { _, _, _, _ in calls.withLock { $0 += 1 }; return 0 })
        for path in [".hermes/cache", ".gemini/antigravity-cli/cache", ".cache/uv",
                     "Library/Application Support/orca/chat-scratch", "Sample.app/Contents/uv"] {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data().write(to: url.appendingPathComponent(".lock"))
            #expect(await executor.execute(item(url), command: .uvPrune) == .unavailable)
        }
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func missingOrSymlinkedLockIsNotEvidenceOfAnIdleCache() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(CacheCleanup.uvPrune.isCacheLocked(at: home))
        let lock = home.appendingPathComponent(".lock")
        let outside = home.appendingPathComponent("unrelated")
        try Data().write(to: outside)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: outside)
        #expect(CacheCleanup.uv.isCacheLocked(at: home))
    }
}

/// Disposable metadata fixture. No executable can run and all calls in these
/// tests go to an injected simulation.
struct NativeCacheFixture: Sendable {
    let home: URL
    let cache: URL
    let binary: URL

    init(home: URL, relative: String = ".cache/uv") throws {
        self.home = home
        cache = home.appendingPathComponent(relative, isDirectory: true)
        binary = home.appendingPathComponent("Cellar/uv/0.13.2/bin/uv")
        let manager = FileManager.default
        try manager.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: binary)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try Data("{}".utf8).write(to: home.appendingPathComponent("Cellar/uv/0.13.2/INSTALL_RECEIPT.json"))
        try manager.createDirectory(at: cache.appendingPathComponent("wheels-v7"), withIntermediateDirectories: true)
        try Data("Signature: 8a477f597d28d172789f06886806bc55".utf8).write(to: cache.appendingPathComponent("CACHEDIR.TAG"))
        try Data().write(to: cache.appendingPathComponent(".lock"))
        try Data(repeating: 1, count: 4096).write(to: cache.appendingPathComponent("wheels-v7/entry"))
    }

    func executor() -> CacheCleanupExecutor {
        CacheCleanupExecutor(resolve: { _ in binary },
                             freeBytes: { _ in 100 },
                             run: { _, _, _, _ in Issue.record("Unexpected execution"); return 1 },
                             home: home, devRoots: { [] }, processes: { [SystemProcessInfo(pid: 10, name: "fixture", executablePath: "")] },
                             prefixes: [home], volumeID: { _ in "fixture" }, isIdle: { _ in true },
                             policy: TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [], protectedLocations: []))
    }
}

extension NativeCacheSafetyTests {
    @Test func verifiedPreviewIsBoundToCommandTargetToolAndVolume() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let target = item(fixture.cache)
        var executor = fixture.executor()
        let preview = try #require(executor.preview(target, command: .uvPrune))
        #expect(preview.arguments == ["cache", "prune"])
        #expect(preview.destination == ["UV_CACHE_DIR": fixture.cache.path])
        #expect(await executor.execute(target, command: .uv, preview: preview) == .unavailable)
        #expect(await executor.execute(target, command: .uvPrune, preview: preview, isReadOnly: { true }) == .unavailable)
        #expect(await executor.execute(item(home), command: .uvPrune, preview: preview) == .unavailable)
        executor.policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [],
                                            protectedLocations: [fixture.cache.appendingPathComponent("wheels-v7")])
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .unavailable)
        executor.policy = fixture.executor().policy
        executor.volumeID = { _ in "different" }
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .unavailable)
        executor.volumeID = { _ in nil }
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .unavailable)
        executor.volumeID = { _ in "fixture" }
        executor.isIdle = { _ in false }
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .inUse)
        executor.isIdle = { _ in true }
        try Data("#!/bin/sh\nexport UV_CACHE_DIR=/somewhere-else".utf8).write(to: fixture.binary)
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .unavailable)
        #expect(executor.preview(target, command: .uv) == nil)
    }

    @Test func cacheSwapOrMixedScopeRequiresNewInspection() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let target = item(fixture.cache)
        let executor = fixture.executor()
        let preview = try #require(executor.preview(target, command: .uv))
        let auth = fixture.cache.appendingPathComponent("credentials")
        try Data().write(to: auth)
        #expect(executor.preview(target, command: .uv) == nil)
        #expect(await executor.execute(target, preview: preview) == .unavailable)
        try FileManager.default.removeItem(at: auth)
        let oldRoot = home.appendingPathComponent("old")
        try FileManager.default.moveItem(at: fixture.cache.deletingLastPathComponent(), to: oldRoot)
        try FileManager.default.createSymbolicLink(at: fixture.cache.deletingLastPathComponent(), withDestinationURL: oldRoot)
        #expect(executor.preview(target, command: .uv) == nil)
        #expect(await executor.execute(target, preview: preview) == .unavailable)
    }
}

extension NativeCacheSafetyTests {
    @Test func cancellationAndReadOnlyChangesStopBeforeLaunch() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let target = item(fixture.cache)
        let executor = fixture.executor()
        let preview = try #require(executor.preview(target, command: .uv))
        let readOnly = OSAllocatedUnfairLock(initialState: false)
        let result = await executor.execute(target, preview: preview) {
            readOnly.withLock { active in
                defer { active = true }
                return active
            }
        }
        #expect(result == .unavailable)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await executor.execute(target, preview: preview)
        }.value
        #expect(cancelled == .cancelled)
    }
}
