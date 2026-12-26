import Foundation
import Testing

@testable import RadixCore

struct AIToolCatalogTests {
    @Test
    func claudeCleanupAllowsOnlyIdleKnownCaches() throws {
        let claude = try #require(AIToolCatalog.tool(id: "claude"))
        let root = "Library/Application Support/Claude"
        let caches = [
            "Cache.noindex", "Code Cache", "GPUCache", "GraphiteDawnCache",
            "DawnWebGPUCache", "DawnGraphiteCache", "Shared Dictionary"
        ]
        let vms = ["vm_bundles", "claude-code-vm"]
        #expect(vms.allSatisfy { vm in claude.locations.contains { $0.path.hasSuffix("/" + vm) && $0.category == .appData } })
        let locations = claude.locations.map {
            AIUsageLocation(
                toolID: claude.id, url: AIToolCatalog.resolveURL(for: $0, home: URL(filePath: "/Users/test")),
                category: $0.category, allocatedSize: 1, fileCount: 1
            )
        }
        // An exact allowlist keeps the root, browser state and extensions protected.
        for running in [true, false] {
            let allowed = locations.filter { AIUsageCleanup.canTrash($0, toolRunning: running) }
            let expected = running ? [] : caches
            #expect(allowed.map { $0.url.path }.sorted() == expected.map { "/Users/test/\(root)/\($0)" }.sorted())
        }
    }

    @Test
    func claudeStartedAfterScanBlocksBothVMsAtMoveTime() throws {
        let claude = try #require(AIToolCatalog.tool(id: "claude"))
        let processes = [SystemProcessInfo(pid: 42, name: "Claude", executablePath: "/Applications/Claude.app/Contents/MacOS/Claude")]
        for entry in claude.locations where entry.path.hasSuffix("vm_bundles") || entry.path.hasSuffix("claude-code-vm") {
            let vm = AIUsageLocation(toolID: claude.id, url: URL(filePath: entry.path),
                                     category: .models, allocatedSize: 1, fileCount: 1)
            #expect(!AIUsageCleanup.canTrash(vm, toolRunning: false))
            #expect(!AIUsageCleanup.canMoveNow(vm) { processes })
            #expect(!AIUsageCleanup.canMoveNow(vm) { [] })
        }
    }

    @Test
    func testCatalogHasUniqueStableIdentifiers() {
        let ids = AIToolCatalog.tools.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(!ids.isEmpty)
        for tool in AIToolCatalog.tools {
            #expect(!tool.name.isEmpty)
            #expect(!tool.symbolName.isEmpty)
            #expect(!tool.locations.isEmpty)
            #expect(AIToolCatalog.tool(id: tool.id) == tool)
        }
    }

    @Test
    func testResolveURLHandlesRelativeAndAbsolutePaths() {
        let home = URL(filePath: "/Users/tester")
        let relative = AIToolLocationDefinition(path: ".ollama/models", category: .models)
        #expect(
            AIToolCatalog.resolveURL(for: relative, home: home).path
                == "/Users/tester/.ollama/models"
        )
        let absolute = AIToolLocationDefinition(path: "/opt/models", category: .models)
        #expect(AIToolCatalog.resolveURL(for: absolute, home: home).path == "/opt/models")
    }

    @Test
    func testMatchesProcessByNamePrefixCaseInsensitively() {
        let ollama = AIToolCatalog.tool(id: "ollama")!
        #expect(AIToolCatalog.matchesProcess(ollama, processName: "Ollama", executablePath: ""))
        #expect(AIToolCatalog.matchesProcess(ollama, processName: "ollama-runner", executablePath: ""))
        #expect(!AIToolCatalog.matchesProcess(ollama, processName: "safari", executablePath: ""))
    }

    @Test
    func testMatchesProcessByPathFragment() {
        let cursor = AIToolCatalog.tool(id: "cursor")!
        #expect(
            AIToolCatalog.matchesProcess(
                cursor,
                processName: "Electron",
                executablePath: "/Applications/Cursor.app/Contents/MacOS/Cursor"
            )
        )
        #expect(
            !AIToolCatalog.matchesProcess(
                cursor,
                processName: "Electron",
                executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
            )
        )
    }

    @Test
    func testMatchingToolsReturnsCatalogOrder() {
        let matches = AIToolCatalog.matchingTools(
            processName: "ollama",
            executablePath: "/usr/local/bin/ollama"
        )
        #expect(matches.contains { $0.id == "ollama" })
    }
}

struct AIUsageScannerTests {
    @Test
    func testNonNestedTotalSkipsChildrenOfMeasuredRoots() {
        let root = AIUsageLocation(
            toolID: "cursor",
            url: URL(filePath: "/Users/t/Library/Application Support/Cursor"),
            category: .appData,
            allocatedSize: 1000,
            fileCount: 10
        )
        let nested = AIUsageLocation(
            toolID: "cursor",
            url: URL(filePath: "/Users/t/Library/Application Support/Cursor/Cache"),
            category: .caches,
            allocatedSize: 400,
            fileCount: 4
        )
        let sibling = AIUsageLocation(
            toolID: "cursor",
            url: URL(filePath: "/Users/t/.cursor/extensions"),
            category: .appData,
            allocatedSize: 250,
            fileCount: 2
        )
        #expect(AIUsageScanner.nonNestedTotal(of: [root, nested, sibling]) == 1250)
        #expect(AIUsageScanner.nonNestedTotal(of: [nested, root, sibling]) == 1250)
        #expect(AIUsageScanner.nonNestedTotal(of: []) == 0)
    }

    @Test
    func testNonNestedTotalDoesNotTreatPrefixSiblingsAsNested() {
        let a = AIUsageLocation(
            toolID: "x", url: URL(filePath: "/a/app"), category: .appData, allocatedSize: 10, fileCount: 1
        )
        let b = AIUsageLocation(
            toolID: "x", url: URL(filePath: "/a/app-other"), category: .appData, allocatedSize: 20, fileCount: 1
        )
        #expect(AIUsageScanner.nonNestedTotal(of: [a, b]) == 30)
    }

    @Test
    func testNonNestedTotalIsCaseInsensitive() {
        // APFS default volumes are case-insensitive: a child differing only
        // in case from its measured root must not be counted twice.
        let root = AIUsageLocation(
            toolID: "x", url: URL(filePath: "/Users/t/Library/Application Support/Cursor"),
            category: .appData, allocatedSize: 1000, fileCount: 10
        )
        let nested = AIUsageLocation(
            toolID: "x", url: URL(filePath: "/users/t/library/application support/cursor/cache"),
            category: .caches, allocatedSize: 400, fileCount: 4
        )
        #expect(AIUsageScanner.nonNestedTotal(of: [root, nested]) == 1000)
    }

    @Test
    func testMatchProcessesPrefersPathEvidenceOverSharedName() {
        let desktop = SystemProcessInfo(
            pid: 101,
            name: "Claude",
            executablePath: "/Applications/Claude.app/Contents/MacOS/Claude"
        )
        let cli = SystemProcessInfo(
            pid: 102,
            name: "claude",
            executablePath: "/Users/t/.claude/local/claude"
        )
        let matches = AIUsageScanner.matchProcesses([desktop, cli])
        #expect(matches["claude"]?.map(\.pid) == [101])
        #expect(matches["claude-code"]?.map(\.pid) == [102])
    }

    @Test
    func testMatchProcessesIgnoresUnrelatedProcesses() {
        let safari = SystemProcessInfo(
            pid: 200, name: "Safari", executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
        )
        #expect(AIUsageScanner.matchProcesses([safari]).isEmpty)
    }

    @Test
    func testDirectorySizeMeasurerCountsFilesAndAllocatedBytes() throws {
        let directory = try makeAITemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = Data(repeating: 0x41, count: 8192)
        try payload.write(to: directory.appending(path: "a.bin"))
        try payload.write(to: directory.appending(path: "b.bin"))
        let subdirectory = directory.appending(path: "nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        try payload.write(to: subdirectory.appending(path: "c.bin"))

        let measurement = try DirectorySizeMeasurer.measure(directory)
        #expect(measurement.fileCount == 3)
        #expect(measurement.allocatedSize >= 3 * 8192)
    }

    @Test
    func testDirectorySizeMeasurerDoesNotFollowSymlinks() throws {
        let directory = try makeAITemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appending(path: "real", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 4096).write(to: target.appending(path: "file.bin"))
        try FileManager.default.createSymbolicLink(
            at: directory.appending(path: "link"),
            withDestinationURL: target
        )

        let measurement = try DirectorySizeMeasurer.measure(directory)
        #expect(measurement.fileCount == 1)
    }

    @Test
    func testScanDetectsToolStorageUnderHome() async throws {
        let home = try makeAITemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let models = home.appending(path: ".ollama/models", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data(repeating: 0x43, count: 16384).write(to: models.appending(path: "blob.bin"))

        let snapshot = try await AIUsageScanner.scan(home: home, processes: [], environment: [:])
        let ollama = try #require(snapshot.tools.first { $0.id == "ollama" })
        #expect(ollama.totalAllocatedSize >= 16384)
        #expect(!ollama.isRunning)
        #expect(snapshot.totalAllocatedSize == ollama.totalAllocatedSize)
        #expect(snapshot.runningToolCount == 0)
    }

    @Test
    func testScanReportsRunningProcessEvenWithoutStorage() async throws {
        let home = try makeAITemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let process = SystemProcessInfo(
            pid: 4242, name: "ollama", executablePath: "/usr/local/bin/ollama"
        )
        let snapshot = try await AIUsageScanner.scan(home: home, processes: [process], environment: [:])
        let ollama = try #require(snapshot.tools.first { $0.id == "ollama" })
        #expect(ollama.isRunning)
        #expect(ollama.locations.isEmpty)
        #expect(snapshot.runningToolCount == 1)
    }

    @Test
    func testScanEmptyHomeProducesNoTools() async throws {
        let home = try makeAITemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let snapshot = try await AIUsageScanner.scan(home: home, processes: [], environment: [:])
        #expect(snapshot.tools.isEmpty)
        #expect(snapshot.totalAllocatedSize == 0)
    }
}

private func makeAITemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "radix-ai-usage-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}