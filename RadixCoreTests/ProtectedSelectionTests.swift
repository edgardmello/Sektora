import Foundation
import Testing
@testable import RadixCore

@Suite("Protected cleanup selections")
struct ProtectedSelectionTests {
    @Test func mixedCachesAndClosedVMNeverReachRemoval() {
        // Reproduce a stale scan with the old, unsafe categories.
        let tools = [
            ("gemini", ".gemini/antigravity-cli/cache", AIUsageCategory.caches),
            ("hermes", ".hermes/cache", .caches),
            ("claude", "Library/Application Support/Claude/vm_bundles", .models)
        ].map { id, path, category in
            let item = AIUsageLocation(toolID: id, url: URL(filePath: "/Users/fixture/" + path),
                                       category: category, allocatedSize: 100, fileCount: 1)
            return AIToolUsage(definition: AIToolCatalog.tool(id: id)!, locations: [item], processes: [])
        }
        let snapshot = AIUsageSnapshot(tools: tools, scannedAt: .now)
        #expect(AIUsageCleanup.reclaimableLocations(of: snapshot).filter { $0.category == .caches }.isEmpty)
        #expect(AIUsageCleanup.reclaimableSize(of: snapshot) == 0)
        for item in tools.flatMap(\.locations) {
            #expect(!AIUsageCleanup.canTrash(item, toolRunning: false))
            #expect(!AIUsageCleanup.canMoveNow(item, processes: { [] }))
        }
    }
}

extension ProtectedSelectionTests {
    @Test @MainActor func unknownCachesNeverEnterBatchOrStaleSelection() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        for path in [".cache/codex-runtimes", ".cache/casa3d-barra", ".cache/unknown", "Library/Caches/unknown"] {
            let folder = home.appending(path: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8192).write(to: folder.appending(path: "unique.png"))
        }
        let model = CleanModel(codeSignCloneRoot: nil, volumeReadings: { [] })
        model.apply(try await CleanScanner.scan(home: home, processes: []))
        let items = model.categories.flatMap(\.items)
        #expect(items.count == 4)
        model.selectAll(in: .xdgCaches)
        model.selectAll(in: .userCaches)
        #expect(model.selectedIDs.isEmpty)
        model.selectedIDs = Set(items.map(\.url))
        #expect(model.selectedItems.isEmpty)
        #expect(model.freedSize(for: items) == 0)
    }

    @Test func manualRoutesRejectProtectedPathsAndTheirParents() {
        let home = URL(filePath: "/Users/fixture")
        let policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [])
        for path in ["Library/Application Support/orca/chat-scratch/model.glb", "Library/Application Support",
                     "Library/Application Support/Claude/vm_bundles/rootfs.img", ".hermes/cache/uv",
                     ".cache/codex-runtimes", ".gemini/antigravity-cli", ".codex/sessions/a",
                     "Library/Containers/com.docker.docker", ".ollama/models",
                     "App.app/Contents/node_modules", "orca/workspaces/p/dist/file.js", ".Trash",
                     "Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img.raw"] {
            for prefix in ["", "/System/Volumes/Data"] {
                let url = URL(filePath: prefix + home.path + "/" + path)
                #expect(policy.blockReason(for: url) != nil)
                #expect(policy.blocksPermanentDeletion(at: url, isDirectory: true))
            }
        }
        #expect(policy.blockReason(for: home.appending(path: "Documents/photo.jpg")) == nil)
    }
}

import os

extension ProtectedSelectionTests {
    @Test func directExecutionBindsThePreviewAndRechecksActivity() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = SystemProcessInfo(pid: 1, name: "test", executablePath: "/test")
        let busy = SystemProcessInfo(pid: 2, name: "Claude", executablePath: "/Applications/Claude.app/Contents/MacOS/Claude")
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let executor = ToolTrashExecutor(home: home, processes: { calls.withLock { $0.isEmpty ? [fixture] : [busy] } },
                                         isIdle: { _ in true }, move: { url in calls.withLock { $0.append(url) } })
        func candidate(_ path: String) throws -> AIUsageLocation {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data([1]).write(to: url.appending(path: "file"))
            var item = AIUsageLocation(toolID: "claude", url: url, category: .caches, allocatedSize: 4096, fileCount: 1)
            item.preview = CleanupPreview.capture(url)
            try #require(item.preview != nil)
            return item
        }
        let paths = [".gemini/antigravity-cli/cache", ".hermes/cache", "Library/Application Support/orca/chat-scratch",
                     ".cache/codex-runtimes", ".cache/casa3d-barra", "Library/Application Support/Claude/vm_bundles"]
        let unsafe = try paths.map(candidate)
        var first = try candidate("Library/Application Support/Claude/GPUCache")
        let second = try candidate("Library/Application Support/Claude/Code Cache")
        let valid = first
        first.preview = second.preview
        let invalid = await executor.execute((unsafe + [first]).map(ToolTrashRequest.ai), isReadOnly: { false })
        #expect(invalid.blocked.count == paths.count + 1)
        #expect(invalid.reasons == [.policyOrProcess: paths.count, .previewOrActivity: 1])
        let log = CleanupActivityLog.line(for: invalid)
        #expect(log.contains("previewOrActivity=1"))
        #expect(!log.contains(home.path))
        #expect(!log.contains("chat-scratch"))
        #expect(calls.withLock { $0.isEmpty })
        let validating = ToolTrashExecutor(home: home, processes: { [fixture] }, isIdle: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return false
        }, move: { url in calls.withLock { $0.append(url) } })
        let interrupted = await Task {
            await validating.execute([.ai(valid), .ai(second)], isReadOnly: { false })
        }.value
        #expect(interrupted.interrupted == 2)
        #expect(interrupted.blocked.isEmpty)
        #expect(calls.withLock { $0.isEmpty })
        let result = await executor.execute([.ai(valid), .ai(second)], isReadOnly: { false })
        #expect(result.moved == [valid.url])
        #expect(result.blocked == [second.url])
        #expect(calls.withLock { $0 } == [valid.url])
        calls.withLock { $0 = [] }
        try FileManager.default.moveItem(at: valid.url, to: home.appending(path: "old"))
        try FileManager.default.createSymbolicLink(at: valid.url, withDestinationURL: second.url)
        let replaced = await executor.execute([.ai(valid)], isReadOnly: { false })
        #expect(replaced.moved.isEmpty)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await executor.execute([.ai(second)], isReadOnly: { false })
        }.value
        #expect(cancelled.interrupted == 1)
        #expect(calls.withLock { $0.isEmpty })
    }
}

extension ProtectedSelectionTests {
    @Test func interruptedBatchKeepsActualMovesAndSignedMeasurements() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let requests = try ["first", "second"].map { name -> ToolTrashRequest in
            let url = home.appending(path: name)
            try Data([1]).write(to: url)
            var item = CleanItem(url: url, name: name, allocatedSize: 4096, modifiedAt: nil, category: .oldDownloads)
            item.preview = CleanupPreview.capture(url)
            return .clean(item)
        }
        let moved = OSAllocatedUnfairLock(initialState: [URL]())
        let executor = ToolTrashExecutor(home: home, processes: { [SystemProcessInfo(pid: 1, name: "test", executablePath: "")] },
                                         isIdle: { _ in true }, move: { url in moved.withLock { $0.append(url) } },
                                         freeBytes: { _ in moved.withLock { $0.isEmpty ? 900 : 700 } })
        let report = await executor.execute(requests, isReadOnly: { moved.withLock { !$0.isEmpty } })
        #expect(report.moved == [requests[0].url])
        #expect(report.interrupted == 1)
        #expect(report.observations.first?.change == -200)
        moved.withLock { $0 = [] }
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let first = requests[0].url
        let changed = await executor.execute([requests[0]]) {
            let late = counter.withLock { $0 += 1; return $0 == 2 }
            if late { try? Data([2, 3]).write(to: first, options: .atomic) }
            return false
        }
        #expect(changed.blocked == [first])
        #expect(changed.reasons == [.entryOrVolume: 1])
        #expect(moved.withLock { $0.isEmpty })
    }
}
