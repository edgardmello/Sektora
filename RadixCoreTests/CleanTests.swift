import Foundation
import os
import Testing

@testable import RadixCore

@Suite
struct CleanScannerTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-clean-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func write(_ bytes: Int, to url: URL, modifiedAt: Date? = nil, repeating byte: UInt8 = 0) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: byte, count: bytes).write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    private func result(_ results: [CleanCategoryResult], _ id: CleanCategoryID) -> CleanCategoryResult {
        results.first { $0.id == id }!
    }

    @Test
    func mapsEveryCategoryToItsRiskGroup() {
        let safe: [CleanCategoryID] = [.userCaches, .browserCodeSignClones, .xdgCaches, .browserCaches, .systemLogs, .xcodeDerivedData, .packageCaches, .buildArtifacts]
        let review: [CleanCategoryID] = [.trash, .localSnapshots, .oldDownloads, .duplicateDownloads, .largeOldFiles, .duplicateFiles, .dependencies, .trackedBuildOutput]
        let care: [CleanCategoryID] = [.iosBackups, .mailAttachments, .appLeftovers, .xcodeArchives, .dockerData]
        for id in safe { #expect(id.risk == .safe) }
        for id in review { #expect(id.risk == .review) }
        for id in care { #expect(id.risk == .care) }
        #expect(CleanRisk.safe < CleanRisk.review)
        #expect(CleanRisk.review < CleanRisk.care)
        #expect(Set(CleanCategoryID.allCases.map(\.risk)) == Set(CleanRisk.allCases))
    }

    @Test
    func scanGroupsKnownLocationsAndExcludesBrowserCachesFromUserCaches() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: home.appendingPathComponent("Library/Caches/com.example.app/data.bin"))
        try write(8_192, to: home.appendingPathComponent("Library/Caches/Google/Chrome/Cache/data.bin"))
        try write(2_048, to: home.appendingPathComponent("Library/Logs/app.log"))
        try write(16_384, to: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/Proj-abc/Build/obj.o"))

        let results = try await CleanScanner.scan(home: home).categories
        #expect(results.count == CleanCategoryID.allCases.filter { !$0.isBuildCategory && $0 != .browserCodeSignClones }.count)

        let userCaches = result(results, .userCaches)
        #expect(userCaches.items.map(\.name) == ["com.example.app"])
        #expect(userCaches.items[0].allocatedSize >= 4_096)

        let browser = result(results, .browserCaches)
        #expect(browser.items.map(\.name) == ["Chrome"])
        #expect(browser.items[0].url.path.contains("Google/Chrome"))

        #expect(result(results, .systemLogs).items.map(\.name) == ["app.log"])
        #expect(result(results, .xcodeDerivedData).items.map(\.name) == ["Proj-abc"])
        #expect(result(results, .xcodeDerivedData).items[0].allocatedSize >= 16_384)
    }

    @Test
    func oldDownloadsUseTheAgeCutoff() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        try write(1_024, to: home.appendingPathComponent("Downloads/ancient.dmg"), modifiedAt: now.addingTimeInterval(-120 * 24 * 60 * 60))
        try write(1_024, to: home.appendingPathComponent("Downloads/fresh.dmg"), modifiedAt: now.addingTimeInterval(-2 * 24 * 60 * 60))

        let results = try await CleanScanner.scan(home: home, now: now).categories
        #expect(result(results, .oldDownloads).items.map(\.name) == ["ancient.dmg"])
    }

    @Test
    func duplicateDownloadsKeepTheNewestCopy() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let downloads = home.appendingPathComponent("Downloads")
        try write(2_048, to: downloads.appendingPathComponent("copy-old.pdf"), modifiedAt: now.addingTimeInterval(-3 * 24 * 60 * 60), repeating: 0x41)
        try write(2_048, to: downloads.appendingPathComponent("copy-new.pdf"), modifiedAt: now.addingTimeInterval(-1 * 24 * 60 * 60), repeating: 0x41)
        try write(2_048, to: downloads.appendingPathComponent("same-size.pdf"), modifiedAt: now.addingTimeInterval(-2 * 24 * 60 * 60), repeating: 0x42)

        let results = try await CleanScanner.scan(home: home, now: now).categories
        let duplicates = result(results, .duplicateDownloads)
        #expect(duplicates.items.map(\.name) == ["copy-old.pdf"])
    }

    @Test
    func packageCachesAreSingleItemsAndNotDoubleCounted() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: home.appendingPathComponent(".npm/_cacache/content-v2/entry"))
        try write(4_096, to: home.appendingPathComponent("Library/Caches/Homebrew/downloads/pkg.tar.gz"))
        try write(4_096, to: home.appendingPathComponent("Library/Caches/com.example.app/data.bin"))

        let results = try await CleanScanner.scan(home: home).categories
        let package = result(results, .packageCaches)
        #expect(package.items.contains { $0.url.path.hasSuffix(".npm/_cacache") })
        #expect(package.items.contains { $0.url.lastPathComponent == "Homebrew" })
        #expect(package.items.allSatisfy { $0.allocatedSize >= 4_096 })
        #expect(result(results, .userCaches).items.map(\.name) == ["com.example.app"])
    }

    @Test
    func xdgCachesExcludePackageAndAIToolFolders() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let packages = [".cache/uv", ".npm/_npx", ".bun/install/cache", ".m2/repository", "go/pkg/mod"]
        for path in packages {
            try write(4_096, to: home.appendingPathComponent(path + "/nested/file"))
        }
        let cache = home.appendingPathComponent(".cache")
        for name in ["huggingface", "lm-studio", "gpt4all", "llama.cpp", "uv-tools", ".example"] {
            try write(4_096, to: cache.appendingPathComponent(name + "/nested/file"))
        }
        try write(4_096, to: cache.appendingPathComponent("loose-file"))
        try FileManager.default.createSymbolicLink(
            at: cache.appendingPathComponent("alias"), withDestinationURL: cache.appendingPathComponent("uv")
        )

        let results = try await CleanScanner.scan(home: home).categories
        let packageItems = result(results, .packageCaches).items
        #expect(packageItems.map { $0.url.path }.sorted() == packages.map { home.appendingPathComponent($0).path }.sorted())
        let xdg = result(results, .xdgCaches)
        #expect(xdg.items.map(\.name).sorted() == [".example", "uv-tools"])
        #expect(xdg.items.allSatisfy { $0.category == .xdgCaches })
        #expect(results.flatMap(\.items).count == packages.count + 2)
    }

    @Test
    func developerScansPruneVMRootsAndNestedSelections() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let docker = home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms")
        let orb = home.appendingPathComponent("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data")
        let old = Date().addingTimeInterval(-CleanScanner.largeFileAge - 3600)
        for root in [docker, orb] {
            try write(2_097_152, to: root.appendingPathComponent("0/data/Docker.raw"), modifiedAt: old)
            try write(4096, to: root.appendingPathComponent("0/package.json"))
            try write(4096, to: root.appendingPathComponent("0/node_modules/pkg"))
        }
        try write(4096, to: orb.appendingPathComponent("data.img.raw"))
        let roots = [home, docker.appendingPathComponent("0"), orb]
        let scan = try await CleanScanner.scan(home: home, devRoots: roots, processes: [])
        #expect(scan.categories.flatMap(\.items).allSatisfy { $0.category == .dockerData })
        let oldItems = try CleanScanner.largeOldItems(
            in: roots, now: Date(), minSize: 1, exclusions: .init([docker, orb]), tick: {}
        )
        #expect(oldItems.isEmpty)
        let large = try await LargeFilesScanner.scan(
            roots: roots, minimumSize: 1, exclusions: .virtualMachines(home: home)
        )
        #expect(large.isEmpty)
    }

    @Test(arguments: [true, false])
    func xdgSymlinksNeverExposeApplicationData(linkRoot: Bool) async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = home.appendingPathComponent("Library/Application Support/Claude")
        for name in ["IndexedDB", "Local Storage", "uv"] {
            try write(4096, to: data.appendingPathComponent(name + "/state"))
        }
        let cache = home.appendingPathComponent(".cache")
        if linkRoot {
            try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: data)
        } else {
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            for name in ["alias", "uv"] {
                try FileManager.default.createSymbolicLink(at: cache.appendingPathComponent(name), withDestinationURL: data)
            }
        }
        let scan = try await CleanScanner.scan(home: home)
        #expect(scan.categories.flatMap(\.items).isEmpty)
    }

    @Test
    func developerHomeDoesNotCountNpxDependenciesTwice() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let nested = home.appendingPathComponent(".npm/_npx/id")
        for root in [nested, home.appendingPathComponent("project")] {
            try write(4096, to: root.appendingPathComponent("package.json"))
            try write(4096, to: root.appendingPathComponent("node_modules/pkg"))
        }
        let scan = try await CleanScanner.scan(home: home, devRoots: [home, nested], processes: [])
        #expect(result(scan.categories, .packageCaches).items.map(\.name) == ["_npx"])
        #expect(result(scan.categories, .trackedBuildOutput).items.map { $0.projectRoot?.lastPathComponent } == ["project"])
    }

    @Test
    func brewDisablesOrphanRemoval() {
        let env = CacheCleanup.brew.environment(for: URL(fileURLWithPath: "/fixture"))
        #expect(env["HOMEBREW_NO_AUTOREMOVE"] == "1")
        #expect(env["HOMEBREW_CACHE"] == "/fixture")
    }

    @Test
    func discoversManagedNodeBinsInNumericOrderAndChecksNpxSupport() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = [".nvm/versions/node/v9.0/bin", ".nvm/versions/node/v22.0/bin",
                     ".local/share/mise/shims", ".local/share/mise/installs/node/20/bin", ".volta/bin", "custom"]
        for path in paths {
            let npm = home.appendingPathComponent(path + "/npm")
            try write(4096, to: npm)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npm.path)
        }
        let dirs = CacheCleanup.searchDirectories(home: home, path: home.path + "/custom:.:relative")
            .filter { $0.hasPrefix(home.path) }
        #expect(Set(dirs) == Set(paths.map { home.path + "/" + $0 }))
        let versionDirs = dirs.filter { $0.contains("/.nvm/") }
        let npm = try #require(CacheCleanup.npm.executable(in: versionDirs))
        #expect(npm.path.hasSuffix("v22.0/bin/npm"))
        let source = npm.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/commands/cache.js")
        try write(4096, to: source)
        #expect(CacheCleanup.npx.executable(in: versionDirs) == nil)
        try Data("static usage = ['npx rm [<key>...]']".utf8).write(to: source)
        #expect(CacheCleanup.npx.executable(in: versionDirs) == npm)
    }

    @Test
    func timeoutStopsHarmlessProcess() async throws {
        await #expect(throws: CacheCleanupExecutor.ProcessError.timeout) {
            try await CacheCleanupExecutor.runProcess(URL(filePath: "/bin/sleep"), ["30"], [:], timeout: .milliseconds(50))
        }
    }

    @Test
    func cancellationStopsHarmlessProcess() async throws {
        let task = Task {
            try await CacheCleanupExecutor.runProcess(URL(filePath: "/bin/sleep"), ["30"], [:], timeout: nil)
        }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test @MainActor
    func toolCachesNeverJoinTrashSelectionOrRunDuringScanOrReadOnlyMode() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        for path in [".npm/_cacache", ".npm/_npx", ".cache/uv", "Library/Caches/Homebrew", "Library/Caches/pip"] {
            try write(4096, to: home.appendingPathComponent(path + "/entry"))
        }
        let scan = try await CleanScanner.scan(home: home)
        let model = CleanModel(executor: CacheCleanupExecutor(
            resolve: { $0 == .brew ? nil : URL(fileURLWithPath: "/fake") },
            run: { _, _, _, _ in Issue.record("Unexpected cleanup"); return 1 }
        ))
        model.apply(scan)
        let items = result(scan.categories, .packageCaches).items
        #expect(items.compactMap(\.cleanupCommand?.display).sorted() == [
            "brew cleanup --prune=all", "npm cache clean --force", "npm cache npx rm --force", "uv cache clean"
        ])
        #expect(model.categories.flatMap(\.items).allSatisfy { $0.nativePreview == nil })
        model.selectAll(in: .packageCaches)
        #expect(model.selectedIDs.isEmpty)
        model.selectedIDs = Set(items.map(\.url))
        #expect(model.selectedItems.isEmpty)
        for item in items {
            await model.runConfirmedCleanup(item, readOnly: item.cleanupCommand != .brew)
        }
        #expect(model.cleanupResult == nil)
    }

    @Test
    func commandMeasuresFreeBytesAndHandlesMissingToolAndFailure() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let url = fixture.cache
        let item = CleanItem(url: url, name: "uv", allocatedSize: 4096, modifiedAt: nil,
                             category: .packageCaches, cleanupCommand: .uv)
        let ran = OSAllocatedUnfairLock(initialState: false)
        var executor = CacheCleanupExecutor(
            resolve: { _ in nil },
            freeBytes: { _ in ran.withLock { $0 ? 200 : 100 } },
            run: { executable, arguments, env, timeout in
                #expect(timeout == nil)
                #expect(executable == fixture.binary)
                #expect(arguments == ["cache", "clean"])
                #expect(env["UV_CACHE_DIR"] == url.path)
                ran.withLock { $0 = true }
                return 0
            },
            home: home, devRoots: { [] }, processes: { [SystemProcessInfo(pid: 10, name: "fixture", executablePath: "")] },
                             prefixes: [home], volumeID: { _ in "fixture" }, isIdle: { _ in true }
        )
        #expect(executor.preview(item, command: .uv) == nil)
        #expect(await executor.execute(item) == .unavailable)
        #expect(!ran.withLock { $0 })
        executor.resolve = { _ in fixture.binary }
        let preview = try #require(executor.preview(item, command: .uv))
        #expect(await executor.execute(item, preview: preview) == .completed(gain: 100))
        #expect(await executor.execute(item, preview: preview) == .completed(gain: 0))
        executor.freeBytes = { _ in nil }
        #expect(await executor.execute(item, preview: preview) == .completed(gain: nil))
        executor.run = { _, _, _, _ in 1 }
        #expect(await executor.execute(item, preview: preview) == .failed)
    }

    @Test
    func orbStackImageUsesAllocatedBytesAlongsideDockerVMs() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms/0/disk"))
        let image = home.appendingPathComponent("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img.raw")
        try write(4_096, to: image)
        let handle = try FileHandle(forWritingTo: image)
        try handle.truncate(atOffset: 256 * 1024 * 1024)
        try handle.close()
        var info = stat()
        try #require(stat(image.path, &info) == 0)
        let allocated = Int64(info.st_blocks) * 512
        try #require(allocated > 0 && allocated < info.st_size)

        let results = try await CleanScanner.scan(home: home).categories
        let docker = result(results, .dockerData)
        #expect(docker.items.map(\.name).sorted() == ["0", "data.img.raw"])
        let item = try #require(docker.items.first { $0.name == "data.img.raw" })
        #expect(item.category == .dockerData)
        #expect(item.allocatedSize == allocated)
        #expect(item.cleanupCommand == .orbStack)
        #expect(docker.items.allSatisfy { !$0.canTrash && $0.cleanupCommand?.arguments == ["builder", "prune", "--force"] })
        #expect(item.cleanupCommand?.environment(for: image)["DOCKER_HOST"]?.hasSuffix("/.orbstack/run/docker.sock") == true)
        #expect(docker.items.first { $0.name == "0" }?.cleanupCommand == .docker)
    }

    @Test
    func emptyHomeReturnsEveryCategoryEmpty() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let results = try await CleanScanner.scan(home: home).categories
        #expect(results.count == CleanCategoryID.allCases.filter { !$0.isBuildCategory && $0 != .browserCodeSignClones }.count)
        #expect(results.allSatisfy { $0.items.isEmpty && $0.totalSize == 0 })
    }

    @Test
    func reportsEachCategoryOnceAndKeepsTheFixedOrder() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let old = now.addingTimeInterval(-CleanScanner.oldDownloadAge - 3600)
        try write(4096, to: home.appendingPathComponent("Library/Caches/com.example.app/data.bin"))
        try write(4096, to: home.appendingPathComponent(".cache/tool/data.bin"))
        try write(4096, to: home.appendingPathComponent("Library/Caches/Google/Chrome/data.bin"))
        try write(4096, to: home.appendingPathComponent("Library/Logs/app.log"))
        try write(4096, to: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/Proj/obj.o"))
        try write(4096, to: home.appendingPathComponent(".npm/_cacache/data.bin"))
        try write(4096, to: home.appendingPathComponent("Downloads/old.zip"), modifiedAt: old)
        try write(4096, to: home.appendingPathComponent("Downloads/a.bin"), repeating: 7)
        try write(4096, to: home.appendingPathComponent("Downloads/b.bin"), repeating: 7)
        try write(4096, to: home.appendingPathComponent("Library/Application Support/MobileSync/Backup/device/data"))
        try write(4096, to: home.appendingPathComponent("Library/Developer/Xcode/Archives/2024-01-01/App.xcarchive/Info.plist"))
        try write(4096, to: home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms/0/Docker.raw"))
        let dev = home.appendingPathComponent("dev")
        try write(4096, to: dev.appendingPathComponent("crate/Cargo.toml"))
        try write(4096, to: dev.appendingPathComponent("crate/target/obj.o"))
        try write(4096, to: dev.appendingPathComponent("web/package.json"))
        try write(4096, to: dev.appendingPathComponent("web/node_modules/pkg"))
        let tracked = dev.appendingPathComponent("tracked")
        try write(4096, to: tracked.appendingPathComponent("Cargo.toml"))
        try write(4096, to: tracked.appendingPathComponent("target/committed.o"))
        for args in [["init", "-q"], ["add", "target/committed.o"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = args
            git.currentDirectoryURL = tracked
            git.environment = ["GIT_CONFIG_NOSYSTEM": "1", "HOME": tracked.path]
            try git.run()
            git.waitUntilExit()
            #expect(git.terminationStatus == 0)
        }
        let copy = Int(CleanScanner.duplicateFileMinSize) + 4096
        try write(copy, to: dev.appendingPathComponent("one/copy.bin"), repeating: 9)
        try write(copy, to: dev.appendingPathComponent("two/copy.bin"), repeating: 9)
        let cloneRoot = home.appendingPathComponent("clones")
        try FileManager.default.createDirectory(at: cloneRoot, withIntermediateDirectories: true)

        let reported = OSAllocatedUnfairLock(initialState: [CleanCategoryResult]())
        let scan = try await CleanScanner.scan(
            home: home, now: now, devRoots: [dev], processes: [], codeSignCloneRoot: cloneRoot,
            onCategory: { category in reported.withLock { $0.append(category) } }
        )

        let order: [CleanCategoryID] = [
            .userCaches, .browserCodeSignClones, .xdgCaches, .browserCaches, .systemLogs,
            .xcodeDerivedData, .packageCaches, .trash, .localSnapshots, .oldDownloads, .duplicateDownloads,
            .iosBackups, .mailAttachments, .appLeftovers, .xcodeArchives, .dockerData, .trackedBuildOutput,
            .largeOldFiles, .duplicateFiles
        ]
        #expect(scan.categories.map(\.id) == order)
        #expect(scan.categories.filter { $0.items.isEmpty }.map(\.id) == [
            .browserCodeSignClones, .trash, .localSnapshots, .mailAttachments, .appLeftovers, .largeOldFiles
        ])
        let calls = reported.withLock { $0 }
        #expect(calls.map(\.id).sorted { $0.rawValue < $1.rawValue } == order.sorted { $0.rawValue < $1.rawValue })
        for category in scan.categories {
            // Partial results carry no removal authority. Finalization attaches previews.
            #expect(calls.first { $0.id == category.id }?.items.map(\.url) == category.items.map(\.url))
        }
    }

    @Test
    func careCategoriesFindBackupsArchivesAndDockerData() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(8_192, to: home.appendingPathComponent("Library/Application Support/MobileSync/Backup/00008110-abc/Manifest.plist"))
        try write(8_192, to: home.appendingPathComponent("Library/Developer/Xcode/Archives/2026-01-01/App.xcarchive/Info.plist"))
        try write(8_192, to: home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"))

        let results = try await CleanScanner.scan(home: home).categories
        #expect(result(results, .iosBackups).items.map(\.name) == ["00008110-abc"])
        #expect(result(results, .xcodeArchives).items.map(\.name) == ["App.xcarchive"])
        #expect(result(results, .dockerData).items.map(\.name) == ["0"])
        #expect(result(results, .iosBackups).risk == .care)
    }

    @Test
    func commandCleanupLogLineDescribesEveryOutcome() {
        func line(_ result: CacheCleanupExecutor.Result) -> String {
            CleanupActivityLog.line(for: .uv, result: result)
        }
        #expect(line(.completed(gain: 123)) == "[manual] uv cache clean: completed, observed change 123 B")
        #expect(line(.completed(gain: nil)) == "[manual] uv cache clean: completed, change unknown")
        #expect(line(.unavailable) == "[manual] uv cache clean: unavailable")
        #expect(line(.failed) == "[manual] uv cache clean: failed")
        #expect(line(.cancelled) == "[manual] uv cache clean: cancelled")
        #expect(line(.timedOut) == "[manual] uv cache clean: timed out")
    }
}

@Suite @MainActor
struct CleanModelProgressTests {
    private func category(_ id: CleanCategoryID, _ names: String...) -> CleanCategoryResult {
        CleanCategoryResult(id: id, items: names.map {
            CleanItem(url: URL(fileURLWithPath: "/tmp/radix-progress/\($0)"), name: $0, allocatedSize: 1_000, modifiedAt: nil, category: id)
        })
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test
    func firstScanShowsCategoriesAsTheyArriveAndARescanWaitsForCompletion() async throws {
        let (release, releaser) = AsyncStream.makeStream(of: Void.self)
        let (reached, reach) = AsyncStream.makeStream(of: Void.self)
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let first = [category(.userCaches, "a"), category(.duplicateDownloads, "b"), category(.largeOldFiles)]
        let second = [category(.userCaches, "c"), category(.duplicateDownloads), category(.largeOldFiles)]
        let model = CleanModel(codeSignCloneRoot: nil) { _, _, _, onCategory in
            let result = scans.withLock { $0 += 1; return $0 } == 1 ? first : second
            onCategory?(result[1])
            onCategory?(result[0])
            reach.yield()
            for await _ in release { break }
            return CleanScanResult(categories: result, runningBuildTools: [])
        }
        var reachedScan = reached.makeAsyncIterator()

        model.refresh()
        try await waitUntil { model.categories.count == 2 }
        #expect(model.categories.map(\.id) == [.userCaches, .duplicateDownloads])
        #expect(model.isScanning && model.scannedAt == nil)
        #expect(model.estimatedSize(for: .userCaches) == nil)
        #expect(model.estimatedSize(for: first[0].items[0]) == nil)
        // Without estimates no size is shown, rather than the listed one.
        #expect(model.shownSize(of: first[0].items) == nil)
        #expect(model.shownSize(for: first[0]) == nil)
        releaser.yield()
        try await waitUntil { !model.isScanning }
        #expect(model.categories.map(\.id) == first.map(\.id))
        #expect(model.estimatedSize(for: .userCaches) == 0)

        _ = await reachedScan.next()
        model.refresh()
        _ = await reachedScan.next()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.categories.flatMap(\.items).map(\.name) == ["a", "b"])
        releaser.yield()
        try await waitUntil { !model.isScanning }
        #expect(model.categories.flatMap(\.items).map(\.name) == ["c"])
    }

    @Test
    func partialFromAReplacedScanIsIgnored() async throws {
        let (release, releaser) = AsyncStream.makeStream(of: Void.self)
        let (reached, reach) = AsyncStream.makeStream(of: Void.self)
        // Separate streams: cancelling the first scan ends its stream.
        let (firstRelease, _) = AsyncStream.makeStream(of: Void.self)
        let firstOnCategory = OSAllocatedUnfairLock<(@Sendable (CleanCategoryResult) -> Void)?>(initialState: nil)
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let stale = category(.buildArtifacts, "old")
        let fresh = category(.userCaches, "new")
        let model = CleanModel(codeSignCloneRoot: nil) { _, _, _, onCategory in
            if scans.withLock({ $0 += 1; return $0 }) == 1 {
                firstOnCategory.withLock { $0 = onCategory }
                reach.yield()
                for await _ in firstRelease { break }
                throw CancellationError()
            }
            onCategory?(fresh)
            // The replaced first scan reports a category after this scan started.
            firstOnCategory.withLock { $0 }?(stale)
            reach.yield()
            for await _ in release { break }
            return CleanScanResult(categories: [fresh], runningBuildTools: [])
        }
        var reachedScan = reached.makeAsyncIterator()

        model.refresh()
        _ = await reachedScan.next()
        model.refresh()
        _ = await reachedScan.next()
        try await waitUntil { !model.categories.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.categories.map(\.id) == [.userCaches])
        releaser.yield()
        try await waitUntil { !model.isScanning }
        #expect(model.categories.map(\.id) == [.userCaches])
    }

    @Test
    func partialAfterACompleteResultIsIgnored() async throws {
        let (release, releaser) = AsyncStream.makeStream(of: Void.self)
        let (reached, reach) = AsyncStream.makeStream(of: Void.self)
        let deliver = OSAllocatedUnfairLock<(@Sendable (CleanCategoryResult) -> Void)?>(initialState: nil)
        let complete = [category(.userCaches, "a")]
        let model = CleanModel(codeSignCloneRoot: nil) { _, _, _, onCategory in
            deliver.withLock { $0 = onCategory }
            reach.yield()
            for await _ in release { break }
            return CleanScanResult(categories: complete, runningBuildTools: [])
        }
        var reachedScan = reached.makeAsyncIterator()

        model.refresh()
        _ = await reachedScan.next()
        model.apply(CleanScanResult(categories: complete, runningBuildTools: []))
        #expect(model.isScanning)
        let late = try #require(deliver.withLock { $0 })
        late(category(.duplicateDownloads, "late"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.categories.map(\.id) == [.userCaches])
        releaser.yield()
        try await waitUntil { !model.isScanning }
    }
}
