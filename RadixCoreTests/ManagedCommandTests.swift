import Foundation
import os
import Testing
@testable import RadixCore

@Suite("Managed cache commands")
struct ManagedCommandTests {
    private let manager = FileManager.default

    private func item(_ url: URL, command: CacheCleanup) -> CleanItem {
        CleanItem(url: url, name: url.lastPathComponent, allocatedSize: 4096, modifiedAt: nil,
                  category: .packageCaches, cleanupCommand: command)
    }

    @Test func separateManagedCachesNeverFollowRouterOrAnotherTarget() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? manager.removeItem(at: home) }
        let first = try NativeCacheFixture(home: home, relative: ".gemini/antigravity-cli/cache/uv")
        let fallback = try NativeCacheFixture(home: home, relative: "Library/Caches/Orca-local-fallback/uv")
        let mixed = first.cache.deletingLastPathComponent()
        try Data("original".utf8).write(to: mixed.appendingPathComponent("auth.json"))
        let uses = OSAllocatedUnfairLock(initialState: [String]())
        var executor = first.executor()
        executor.run = { binary, args, env, _ in
            #expect(binary == first.binary)
            #expect(args == ["cache", "prune"])
            #expect(env["UV_NO_CONFIG"] == "1")
            uses.withLock { $0.append(env["UV_CACHE_DIR"] ?? "") }
            return 0
        }
        let selected = item(first.cache, command: .uv)
        let preview = try #require(executor.preview(selected, command: .uvPrune))
        #expect(executor.preview(item(mixed, command: .uv), command: .uvPrune) == nil)
        #expect(await executor.execute(item(fallback.cache, command: .uv), command: .uvPrune, preview: preview) == .unavailable)
        #expect(await executor.execute(selected, command: .uvPrune, preview: preview) == .completed(gain: 0))
        let router = home.appendingPathComponent("uv")
        try Data("#!/bin/sh\nexport UV_CACHE_DIR=/different".utf8).write(to: router)
        executor.resolve = { _ in router }
        #expect(await executor.execute(selected, command: .uvPrune, preview: preview) == .unavailable)
        #expect(uses.withLock { $0 } == [first.cache.path])
        #expect(try Data(contentsOf: mixed.appendingPathComponent("auth.json")) == Data("original".utf8))
    }
}

extension ManagedCommandTests {
    @Test func externalCacheDisconnectDoesNotRedirectToInternalCache() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? manager.removeItem(at: home) }
        _ = try NativeCacheFixture(home: home, relative: "Library/Caches/Orca-local-fallback/uv")
        let external = try NativeCacheFixture(home: home, relative: "External/Dev/orca-caches/uv")
        let externalVolume = home.appendingPathComponent("External")
        let dev = externalVolume.appendingPathComponent("Dev")
        var executor = external.executor()
        let target = item(external.cache, command: .uv)
        #expect(executor.preview(target, command: .uv) == nil)
        executor.devRoots = { [dev] }
        let preview = try #require(executor.preview(target, command: .uvPrune))
        executor.volumeID = { _ in "replaced" }
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .unavailable)
        executor.volumeID = { _ in "fixture" }
        try manager.moveItem(at: externalVolume, to: home.appendingPathComponent("detached"))
        #expect(await executor.execute(target, command: .uvPrune, preview: preview) == .unavailable)
    }

    @Test func uvAcceptsOnlyInternalLinksAndEmptyGitSentinel() throws {
        let home = try makeTemporaryDirectory()
        defer { try? manager.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let branch = fixture.cache.appendingPathComponent("sdists-v9")
        try manager.createDirectory(at: branch, withIntermediateDirectories: true)
        let marker = branch.appendingPathComponent(".git")
        try Data().write(to: marker)
        let link = fixture.cache.appendingPathComponent("wheels-v7/archive")
        try manager.createSymbolicLink(at: link, withDestinationURL: branch)
        let executor = fixture.executor()
        let target = item(fixture.cache, command: .uv)
        #expect(executor.preview(target, command: .uv) != nil)
        try Data("gitdir: /elsewhere".utf8).write(to: marker)
        #expect(executor.preview(target, command: .uv) == nil)
        try Data().write(to: marker)
        try manager.removeItem(at: link)
        try manager.createSymbolicLink(at: link, withDestinationURL: home)
        #expect(executor.preview(target, command: .uv) == nil)
    }

    @Test func nativeNodePinsSeparateCacheSubtreesAndRejectsUnsupportedNpx() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? manager.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let node = home.appendingPathComponent("Cellar/node/24.1.0/bin/node")
        let npm = home.appendingPathComponent("lib/node_modules/npm")
        let cli = npm.appendingPathComponent("bin/npm-cli.js")
        let cacheSource = npm.appendingPathComponent("lib/commands/cache.js")
        func write(_ text: String, _ url: URL) throws {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try write("{}", home.appendingPathComponent("Cellar/node/24.1.0/INSTALL_RECEIPT.json"))
        try manager.createDirectory(at: node.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: fixture.binary, to: node)
        try manager.createDirectory(at: home.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: home.appendingPathComponent("bin/node"), withDestinationURL: node)
        try write("#!/usr/bin/env node\nrequire('../lib/cli.js')(process)", cli)
        try write(#"{"name":"npm","version":"11.8.1"}"#, npm.appendingPathComponent("package.json"))
        try write("clean [<key>] ; this.npm.flatOptions.cache ; fs.rm(cachePath,", cacheSource)
        try write("flatOptions.cache = join(obj.cache, '_cacache'); flatOptions.npxCache = join(obj.cache, '_npx')",
                  npm.appendingPathComponent("node_modules/@npmcli/config/lib/definitions/definitions.js"))
        let npx = home.appendingPathComponent(".npm/_npx")
        let cacache = home.appendingPathComponent(".npm/_cacache")
        let entry = npx.appendingPathComponent("1234abcd1234abcd")
        try write("{}", entry.appendingPathComponent("package-lock.json"))
        try write(#"{"_npx":{"packages":["demo"]}}"#, entry.appendingPathComponent("package.json"))
        try write("module", entry.appendingPathComponent("node_modules/demo/dist/main.js"))
        try write("item", cacache.appendingPathComponent("content-v2/sha512/aa/bb/item"))
        let active = OSAllocatedUnfairLock(initialState: false)
        var executor = fixture.executor()
        executor.resolve = { _ in cli }
        executor.processes = { [SystemProcessInfo(pid: 33, name: active.withLock { $0 } ? "npm install" : "control", executablePath: "")] }
        let selected = item(npx, command: .npx)
        let sibling = item(cacache, command: .npm)
        #expect(executor.preview(selected, command: .npx) == nil)
        #expect(executor.preview(sibling, command: .npm) != nil)
        try write("npx rm [<key>...] ; fs.rm(npxCache,", cacheSource)
        let preview = try #require(executor.preview(selected, command: .npx))
        #expect(await executor.execute(sibling, command: .npm, preview: preview) == .unavailable)
        active.withLock { $0 = true }
        #expect(await executor.execute(selected, preview: preview) == .inUse)
        active.withLock { $0 = false }
        executor.run = { binary, arguments, env, _ in
            #expect(binary.path == node.resolvingSymlinksInPath().path)
            #expect(arguments == [cli.resolvingSymlinksInPath().path, "cache", "npx", "rm", "--force"])
            #expect(env["npm_config_cache"] == npx.deletingLastPathComponent().path)
            #expect(env["npm_config_logs_max"] == "0")
            #expect(env["HOME"] == "/var/empty")
            return 0
        }
        #expect(await executor.execute(selected, preview: preview) == .completed(gain: 0))
        try write("{}", entry.appendingPathComponent("auth.json"))
        #expect(executor.preview(selected, command: .npx) == nil)
        #expect(await executor.execute(selected, preview: preview) == .unavailable)
    }
}

extension ManagedCommandTests {
    @Test func lateSubstitutionInvalidatesEvenIdenticallyNamedCache() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? manager.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let target = item(fixture.cache, command: .uv)
        var executor = fixture.executor()
        let preview = try #require(executor.preview(target, command: .uv))
        let newCache = home.appendingPathComponent("replacement")
        try manager.copyItem(at: fixture.cache, to: newCache)
        executor.processes = {
            do {
                try FileManager.default.moveItem(at: fixture.cache, to: home.appendingPathComponent("first"))
                try FileManager.default.moveItem(at: newCache, to: fixture.cache)
            } catch { Issue.record(error) }
            return [SystemProcessInfo(pid: 3, name: "fixture", executablePath: "")]
        }
        #expect(await executor.execute(target, preview: preview) == .unavailable)
    }

    @Test func missingPruneInputIsUnknown() throws {
        let home = try makeTemporaryDirectory()
        defer { try? manager.removeItem(at: home) }
        let bytes: Int64? = UvCachePrune.freedBytes(in: home.appendingPathComponent("missing"), tick: {})
        #expect(bytes == nil)
    }
}
